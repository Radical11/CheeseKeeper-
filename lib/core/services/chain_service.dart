// Talks to an Ethereum JSON-RPC node (Ganache/Hardhat/Anvil locally, or any
// public RPC such as Sepolia). Transactions are signed on the phone with the
// key that the CheeseKeeper unlocked, then broadcast here.
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/json_rpc.dart' show RPCError;
import 'package:web3dart/web3dart.dart';

class ChainStatus {
  ChainStatus(this.chainId, this.blockNumber);
  final int chainId;
  final int blockNumber;

  bool get isLocalDevChain => chainId == 1337 || chainId == 31337;

  String get networkName {
    switch (chainId) {
      case 1:
        return 'Ethereum Mainnet';
      case 11155111:
        return 'Sepolia testnet';
      case 17000:
        return 'Holesky testnet';
      case 1337:
        return 'Local Ganache';
      case 31337:
        return 'Local Hardhat/Anvil';
      default:
        return 'Chain $chainId';
    }
  }
}

class FeeQuote {
  FeeQuote(this.gasPrice, this.gasLimit);
  final BigInt gasPrice;
  final int gasLimit;
  BigInt get maxFee => gasPrice * BigInt.from(gasLimit);
}

class ChainException implements Exception {
  ChainException(this.message);
  final String message;
  @override
  String toString() => message;
}

class EthUnits {
  static final BigInt weiPerEth = BigInt.from(10).pow(18);

  /// Parses a decimal ETH amount ("0.25") into wei without floating point.
  static BigInt parseEther(String input) {
    final s = input.trim();
    if (!RegExp(r'^\d+(\.\d{0,18})?$').hasMatch(s) && !RegExp(r'^\.\d{1,18}$').hasMatch(s)) {
      throw const FormatException('Enter an amount like 0.5 (max 18 decimals)');
    }
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? BigInt.zero : BigInt.parse(parts[0]);
    final frac = parts.length > 1 ? parts[1].padRight(18, '0') : '0' * 18;
    return whole * weiPerEth + BigInt.parse(frac);
  }

  /// Formats wei as ETH with up to [decimals] fractional digits.
  static String formatEther(BigInt wei, {int decimals = 6}) {
    final negative = wei.isNegative;
    final v = wei.abs();
    final whole = v ~/ weiPerEth;
    var frac = (v % weiPerEth).toString().padLeft(18, '0').substring(0, decimals);
    frac = frac.replaceFirst(RegExp(r'0+$'), '');
    return '${negative ? '-' : ''}$whole${frac.isEmpty ? '' : '.$frac'}';
  }
}

class ChainService {
  ChainService._();

  static const _rpcKey = 'rpc_url';
  static String _rpcUrl = 'http://127.0.0.1:8545';
  static http.Client _http = http.Client();
  static Web3Client _client = Web3Client(_rpcUrl, _http);

  static String get rpcUrl => _rpcUrl;
  static Web3Client get client => _client;

  /// Default node address: the host PC as seen from where the app runs.
  /// The Android emulator reaches the PC at 10.0.2.2; a physical phone needs
  /// the PC's Wi-Fi IP, set in Settings.
  static Future<String> defaultRpcUrl() async {
    if (!kIsWeb && Platform.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      if (!info.isPhysicalDevice) return 'http://10.0.2.2:8545';
    }
    return 'http://127.0.0.1:8545';
  }

  static Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    configure(prefs.getString(_rpcKey) ?? await defaultRpcUrl());
  }

  static void configure(String url) {
    _rpcUrl = url.trim();
    _http.close();
    _http = http.Client();
    _client = Web3Client(_rpcUrl, _http);
  }

  static Future<void> saveRpcUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https') || uri.host.isEmpty) {
      throw ChainException('Enter a URL like http://192.168.1.50:8545');
    }
    configure(url);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_rpcKey, _rpcUrl);
  }

  static Future<T> _wrap<T>(Future<T> Function() call) async {
    try {
      return await call().timeout(const Duration(seconds: 15));
    } on RPCError catch (e) {
      throw ChainException(_friendly(e.message));
    } catch (e) {
      if (e is ChainException) rethrow;
      throw ChainException('Cannot reach the blockchain node at $_rpcUrl. '
          'Is it running, and is the URL in Settings correct?');
    }
  }

  static String _friendly(String msg) {
    final m = msg.toLowerCase();
    if (m.contains('insufficient funds')) return 'Insufficient funds for amount + network fee.';
    if (m.contains('nonce')) return 'Nonce conflict - wait for the previous transaction and retry.';
    return msg;
  }

  static Future<ChainStatus> status() => _wrap(() async {
        final chainId = await _client.getChainId();
        final block = await _client.getBlockNumber();
        return ChainStatus(chainId.toInt(), block);
      });

  static Future<BigInt> balanceWei(String address) => _wrap(() async {
        final b = await _client.getBalance(EthereumAddress.fromHex(address));
        return b.getInWei;
      });

  static Future<FeeQuote> quote() => _wrap(() async {
        final price = await _client.getGasPrice();
        return FeeQuote(price.getInWei, 21000);
      });

  /// Signs (EIP-155, legacy gas price) and broadcasts an ETH transfer.
  static Future<String> sendEth({
    required Uint8List privateKey,
    required String to,
    required BigInt valueWei,
    FeeQuote? fee,
  }) =>
      _wrap(() async {
        final creds = EthPrivateKey(privateKey);
        final chainId = (await _client.getChainId()).toInt();
        final q = fee ?? await quote();
        final nonce = await _client.getTransactionCount(creds.address, atBlock: const BlockNum.pending());
        final tx = Transaction(
          from: creds.address,
          to: EthereumAddress.fromHex(to),
          value: EtherAmount.inWei(valueWei),
          gasPrice: EtherAmount.inWei(q.gasPrice),
          maxGas: q.gasLimit,
          nonce: nonce,
        );
        final signed = await _client.signTransaction(creds, tx, chainId: chainId);
        return _client.sendRawTransaction(signed);
      });

  /// Returns true/false once mined, null while pending.
  static Future<bool?> receiptStatus(String txHash) => _wrap(() async {
        final r = await _client.getTransactionReceipt(txHash);
        if (r == null) return null;
        return r.status ?? true;
      });

  /// Local dev chains only: sends test ETH from the node's first unlocked
  /// account (Ganache, Hardhat and Anvil all provide funded accounts).
  static Future<String> requestTestEth(String to, {BigInt? amountWei}) => _wrap(() async {
        final status = await ChainService.status();
        if (!status.isLocalDevChain) {
          throw ChainException('Test ETH is only available on a local dev chain '
              '(chain id 1337/31337). For Sepolia use a public faucet.');
        }
        final accounts = await _rpc('eth_accounts', []) as List<dynamic>;
        if (accounts.isEmpty) throw ChainException('The node has no unlocked accounts.');
        final value = amountWei ?? EthUnits.weiPerEth * BigInt.from(10);
        final hash = await _rpc('eth_sendTransaction', [
          {'from': accounts.first, 'to': to, 'value': '0x${value.toRadixString(16)}'}
        ]);
        return hash as String;
      });

  static Future<dynamic> _rpc(String method, List<dynamic> params) async {
    final resp = await _http.post(Uri.parse(_rpcUrl),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}));
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    if (body['error'] != null) {
      throw ChainException((body['error'] as Map)['message']?.toString() ?? 'RPC error');
    }
    return body['result'];
  }
}
