// Talks to the selected EVM network over JSON-RPC: balances, token data,
// fee suggestions, nonce/gas for new transactions, broadcasting.
//
// Nothing here can sign. Transactions are prepared here, signed by the
// CheeseKeeper (see PaymentService) and the signed bytes broadcast here.
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/crypto.dart';
import 'package:web3dart/web3dart.dart';

import '../chain/erc20.dart';
import '../chain/networks.dart';
import '../chain/units.dart';
import '../wallet/device_signer.dart';

class ChainStatus {
  ChainStatus(this.network, this.blockNumber);
  final EvmNetwork network;
  final int blockNumber;

  int get chainId => network.chainId;
  String get networkName => network.name;
  bool get isLocalDevChain => network.isLocal;
}

class ChainException implements Exception {
  ChainException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum FeeSpeed { slow, normal, fast }

/// Price per gas for one speed. EIP-1559 (maxFee + tip) when the chain has
/// a base fee, legacy gasPrice otherwise.
class FeeOption {
  FeeOption.eip1559(this.speed, BigInt maxFee, BigInt tip, BigInt baseFee)
      : maxFeePerGas = maxFee,
        maxPriorityFeePerGas = tip,
        gasPrice = null,
        expectedPerGas = baseFee + tip;

  FeeOption.legacy(this.speed, BigInt price)
      : maxFeePerGas = null,
        maxPriorityFeePerGas = null,
        gasPrice = price,
        expectedPerGas = price;

  final FeeSpeed speed;
  final BigInt? maxFeePerGas;
  final BigInt? maxPriorityFeePerGas;
  final BigInt? gasPrice;

  /// What one unit of gas will probably cost (base fee + tip).
  final BigInt expectedPerGas;

  bool get isEip1559 => maxFeePerGas != null;

  /// The most one unit of gas can cost; the node checks the balance
  /// against this.
  BigInt get maxPerGas => maxFeePerGas ?? gasPrice!;
}

/// A transaction ready to be signed, with everything the review screen shows.
class PreparedTx {
  PreparedTx({
    required this.network,
    required this.from,
    required this.to,
    required this.amount,
    required this.gasLimit,
    required this.fee,
    required this.nonce,
    this.token,
  });

  final EvmNetwork network;
  final String from;

  /// The recipient (for a token transfer: the token recipient, not the
  /// contract).
  final String to;

  /// Null for the network's own coin (ETH).
  final TokenInfo? token;

  /// In the asset's smallest unit.
  final BigInt amount;
  final int gasLimit;
  final FeeOption fee;
  final int nonce;

  String get symbol => token?.symbol ?? network.symbol;
  int get decimals => token?.decimals ?? 18;
  BigInt get maxFeeWei => fee.maxPerGas * BigInt.from(gasLimit);
  BigInt get expectedFeeWei => fee.expectedPerGas * BigInt.from(gasLimit);

  /// The address the transaction is actually sent to (the contract for a
  /// token transfer).
  String get target => token?.address ?? to;

  Transaction transaction() => Transaction(
        from: EthereumAddress.fromHex(from),
        to: EthereumAddress.fromHex(target),
        value: EtherAmount.inWei(token == null ? amount : BigInt.zero),
        data: token == null ? Uint8List(0) : Erc20.transferData(to, amount),
        nonce: nonce,
        maxGas: gasLimit,
        gasPrice: fee.isEip1559 ? null : EtherAmount.inWei(fee.gasPrice!),
        maxFeePerGas: fee.isEip1559 ? EtherAmount.inWei(fee.maxFeePerGas!) : null,
        maxPriorityFeePerGas: fee.isEip1559 ? EtherAmount.inWei(fee.maxPriorityFeePerGas!) : null,
      );

  UnsignedTx unsigned() => UnsignedTx(transaction(), network.chainId);
}

class ChainService {
  ChainService._();

  static const _networkKey = 'ck_network';
  static const _legacyRpcKey = 'rpc_url';
  static const _timeout = Duration(seconds: 20);

  static EvmNetwork _network = Networks.sepolia;
  static http.Client _http = http.Client();
  static int _rpcId = 0;

  static EvmNetwork get network => _network;

  /// Notifies when the selected network changes, so screens can reload.
  static final ValueNotifier<EvmNetwork> current = ValueNotifier(_network);
  static String get rpcUrl => _network.rpcUrl;

  /// Default URL of a Ganache node on the development PC, as seen from
  /// where the app runs (the Android emulator reaches the PC at 10.0.2.2).
  static Future<String> defaultLocalRpcUrl() async {
    if (!kIsWeb && Platform.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      if (!info.isPhysicalDevice) return 'http://10.0.2.2:8545';
    }
    return 'http://127.0.0.1:8545';
  }

  /// Loads the saved network (no network access: startup must not block).
  static Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_networkKey);
    EvmNetwork n = Networks.sepolia;
    if (raw != null) {
      try {
        n = _decode(jsonDecode(raw) as Map<String, dynamic>);
      } catch (_) {
        // corrupt entry: fall back to the default
      }
    } else if (prefs.getString(_legacyRpcKey) != null) {
      n = Networks.local(prefs.getString(_legacyRpcKey)!);
    }
    _apply(n);
  }

  static EvmNetwork _decode(Map<String, dynamic> j) {
    final rpc = j['rpc'] as String;
    final id = j['chainId'] as int;
    switch (j['key']) {
      case 'mainnet':
        return Networks.mainnet.withRpc(rpc);
      case 'sepolia':
        return Networks.sepolia.withRpc(rpc);
      case 'local':
        return Networks.local(rpc, chainId: id);
      default:
        return Networks.custom(rpc, id);
    }
  }

  /// Uses [n] without checking it (tests and startup).
  static void configure(EvmNetwork n) => _apply(n);

  static void _apply(EvmNetwork n) {
    _network = n;
    current.value = n;
    _http.close();
    _http = http.Client();
  }

  /// Switches to [candidate] after checking that its node answers with the
  /// expected chain id. For a local or custom network the chain id is taken
  /// from the node. Saved for the next start.
  static Future<ChainStatus> selectNetwork(EvmNetwork candidate) async {
    final problem = Networks.rpcUrlProblem(candidate.rpcUrl);
    if (problem != null) throw ChainException(problem);
    final probe = http.Client();
    try {
      final id = await _chainIdAt(probe, candidate.rpcUrl);
      EvmNetwork n;
      if (candidate.isLocal) {
        if (!Networks.isLocalChainId(id)) {
          throw ChainException('That node is chain $id, not a local dev chain (1337/31337). '
              'Choose "Custom node" for it.');
        }
        n = Networks.local(candidate.rpcUrl, chainId: id);
      } else if (candidate.isCustom) {
        n = Networks.custom(candidate.rpcUrl, id);
      } else {
        if (id != candidate.chainId) {
          throw ChainException('That node is on chain $id, but ${candidate.name} is chain '
              '${candidate.chainId}. Check the URL.');
        }
        n = candidate;
      }
      _apply(n);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_networkKey, jsonEncode(n.toJson()));
      await prefs.remove(_legacyRpcKey);
      return status();
    } finally {
      probe.close();
    }
  }

  static Future<int> _chainIdAt(http.Client c, String url) async {
    try {
      final r = await _post(c, url, 'eth_chainId', const []);
      return _hex(r as String).toInt();
    } on ChainException {
      rethrow;
    } catch (_) {
      throw ChainException('Cannot reach a node at $url.');
    }
  }

  // ------------------------------------------------------------- JSON-RPC --

  static BigInt _hex(String s) => BigInt.parse(s.startsWith('0x') ? s.substring(2) : s, radix: 16);
  static String _toHex(BigInt v) => '0x${v.toRadixString(16)}';

  static Future<dynamic> _post(http.Client c, String url, String method, List<dynamic> params) async {
    final resp = await c
        .post(Uri.parse(url),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'jsonrpc': '2.0', 'id': ++_rpcId, 'method': method, 'params': params}))
        .timeout(_timeout);
    if (resp.statusCode == 429) throw ChainException('The node is rate-limiting requests. Try again shortly.');
    final Map<String, dynamic> body;
    try {
      body = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (_) {
      throw ChainException('The node at $url gave an invalid answer (HTTP ${resp.statusCode}).');
    }
    final err = body['error'];
    if (err != null) {
      throw ChainException(_friendly(err is Map ? '${err['message']}' : '$err'));
    }
    return body['result'];
  }

  static Future<dynamic> _rpc(String method, List<dynamic> params) => _guard(() => _post(_http, rpcUrl, method, params));

  static Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call().timeout(_timeout);
    } on ChainException {
      rethrow;
    } catch (_) {
      throw ChainException('Cannot reach the ${_network.name} node ($rpcUrl). '
          'Check your internet connection or the network in Settings.');
    }
  }

  static String _friendly(String msg) {
    final m = msg.toLowerCase();
    if (m.contains('insufficient funds')) return 'Not enough ETH for the amount plus the network fee.';
    if (m.contains('nonce too low') || m.contains('already known') || m.contains('replacement')) {
      return 'A previous transaction is still pending. Wait for it to confirm, then retry.';
    }
    if (m.contains('execution reverted') || m.contains('revert')) {
      return 'The contract rejected this transaction (for a token: not enough token balance?).';
    }
    if (m.contains('max fee per gas less than block base fee')) {
      return 'Network fees rose while you were confirming. Review the payment again.';
    }
    return msg;
  }

  // -------------------------------------------------------------- queries --

  static Future<int> chainId() async => _hex(await _rpc('eth_chainId', const []) as String).toInt();

  static Future<ChainStatus> status() async {
    final id = await chainId();
    if (id != _network.chainId) {
      throw ChainException('The node for ${_network.name} reports chain $id instead of '
          '${_network.chainId}. Check the network in Settings.');
    }
    final block = _hex(await _rpc('eth_blockNumber', const []) as String).toInt();
    return ChainStatus(_network, block);
  }

  /// Refuses to continue if the node is not on the selected chain. Called
  /// right before signing.
  static Future<void> assertChain(int expected) async {
    final id = await chainId();
    if (id != expected || _network.chainId != expected) {
      throw ChainException('Network changed (node reports chain $id, expected $expected). Nothing was signed.');
    }
  }

  static Future<BigInt> balanceWei(String address) async =>
      _hex(await _rpc('eth_getBalance', [address, 'latest']) as String);

  static Future<String> _call(String to, String data) async =>
      await _rpc('eth_call', [
        {'to': to, 'data': data},
        'latest'
      ]) as String;

  static Future<BigInt> tokenBalance(TokenInfo token, String owner) async =>
      Erc20.decodeUint(await _call(token.address, Erc20.balanceOfData(owner)));

  /// Reads a token's symbol, decimals and name from its contract.
  static Future<TokenInfo> tokenInfo(String address) async {
    final code = await _rpc('eth_getCode', [address, 'latest']) as String;
    if (code == '0x' || code.isEmpty) throw ChainException('There is no contract at that address on ${_network.name}.');
    try {
      final symbol = Erc20.cleanSymbol(Erc20.decodeString(await _call(address, '0x${Erc20.symbolSelector}')));
      final decimals = Erc20.decodeUint(await _call(address, '0x${Erc20.decimalsSelector}')).toInt();
      String? name;
      try {
        name = Erc20.decodeString(await _call(address, '0x${Erc20.nameSelector}'));
      } catch (_) {
        // name() is optional
      }
      if (symbol.isEmpty || decimals > 36) throw const FormatException('bad token metadata');
      return TokenInfo(
          address: EthereumAddress.fromHex(address).hexEip55, symbol: symbol, decimals: decimals, name: name);
    } on ChainException {
      rethrow;
    } catch (_) {
      throw ChainException('That contract does not look like an ERC-20 token.');
    }
  }

  // ------------------------------------------------------------------ fees --

  /// Slow / normal / fast fee suggestions from the latest block.
  static Future<List<FeeOption>> feeOptions() async {
    final block = await _rpc('eth_getBlockByNumber', ['latest', false]) as Map<String, dynamic>;
    final baseHex = block['baseFeePerGas'] as String?;
    if (baseHex == null) {
      final price = _hex(await _rpc('eth_gasPrice', const []) as String);
      return [
        FeeOption.legacy(FeeSpeed.slow, price),
        FeeOption.legacy(FeeSpeed.normal, price * BigInt.from(115) ~/ BigInt.from(100)),
        FeeOption.legacy(FeeSpeed.fast, price * BigInt.from(140) ~/ BigInt.from(100)),
      ];
    }
    final base = _hex(baseHex);
    BigInt tip;
    try {
      tip = _hex(await _rpc('eth_maxPriorityFeePerGas', const []) as String);
    } on ChainException {
      tip = Units.gwei; // node does not support the call
    }
    if (tip <= BigInt.zero) tip = Units.gwei ~/ BigInt.from(10);
    // maxFee = 2 x base + tip survives six consecutive full blocks; only
    // base + tip is actually charged.
    FeeOption opt(FeeSpeed s, int tipPercent) {
      final t = tip * BigInt.from(tipPercent) ~/ BigInt.from(100);
      return FeeOption.eip1559(s, base * BigInt.two + t, t, base);
    }

    return [opt(FeeSpeed.slow, 100), opt(FeeSpeed.normal, 150), opt(FeeSpeed.fast, 250)];
  }

  static Future<int> estimateGas({
    required String from,
    required String to,
    BigInt? value,
    Uint8List? data,
  }) async {
    final r = await _rpc('eth_estimateGas', [
      {
        'from': from,
        'to': to,
        if (value != null && value > BigInt.zero) 'value': _toHex(value),
        if (data != null && data.isNotEmpty) 'data': '0x${bytesToHex(data)}',
      }
    ]) as String;
    final g = _hex(r).toInt();
    // Plain transfers cost exactly 21000; contract calls get 20 % headroom.
    return g <= 21000 ? g : (g * 6 / 5).ceil();
  }

  /// Builds a transaction and checks the balance covers it.
  static Future<PreparedTx> prepare({
    required String from,
    required String to,
    required BigInt amount,
    TokenInfo? token,
    FeeSpeed speed = FeeSpeed.normal,
    List<FeeOption>? fees,
  }) async {
    final options = fees ?? await feeOptions();
    final fee = options.firstWhere((f) => f.speed == speed);
    final gas = await estimateGas(
      from: from,
      to: token?.address ?? to,
      value: token == null ? amount : null,
      data: token == null ? null : Erc20.transferData(to, amount),
    );
    final nonce = _hex(await _rpc('eth_getTransactionCount', [from, 'pending']) as String).toInt();
    final tx = PreparedTx(
      network: _network,
      from: from,
      to: to,
      token: token,
      amount: amount,
      gasLimit: gas,
      fee: fee,
      nonce: nonce,
    );
    final eth = await balanceWei(from);
    if (token == null) {
      if (eth < amount + tx.maxFeeWei) {
        throw ChainException('Not enough ${_network.symbol}: you have ${Units.format(eth, 18)}, this needs up to '
            '${Units.format(amount + tx.maxFeeWei, 18, maxFraction: 8)} including the network fee.');
      }
    } else {
      final bal = await tokenBalance(token, from);
      if (bal < amount) {
        throw ChainException('Not enough ${token.symbol}: you have ${Units.format(bal, token.decimals)}.');
      }
      if (eth < tx.maxFeeWei) {
        throw ChainException('The network fee is paid in ${_network.symbol}: you need up to '
            '${Units.format(tx.maxFeeWei, 18, maxFraction: 8)} ${_network.symbol} but have ${Units.format(eth, 18)}.');
      }
    }
    return tx;
  }

  /// The largest ETH amount that can be sent to [to] at [speed].
  static Future<BigInt> maxSendable(String from, String to, FeeOption fee) async {
    final eth = await balanceWei(from);
    final gas = await estimateGas(from: from, to: to);
    final max = eth - fee.maxPerGas * BigInt.from(gas);
    return max.isNegative ? BigInt.zero : max;
  }

  /// Broadcasts a signed transaction. Returns its hash after checking that
  /// the node computed the same hash we did.
  static Future<String> broadcast(Uint8List raw) async {
    final expected = '0x${bytesToHex(keccak256(raw))}';
    final hash = await _rpc('eth_sendRawTransaction', ['0x${bytesToHex(raw)}']) as String;
    if (hash.toLowerCase() != expected) {
      throw ChainException('The node returned an unexpected transaction hash ($hash).');
    }
    return hash;
  }

  /// true/false once mined, null while pending.
  static Future<bool?> receiptStatus(String txHash) async {
    final r = await _rpc('eth_getTransactionReceipt', [txHash]);
    if (r == null) return null;
    final s = (r as Map<String, dynamic>)['status'] as String?;
    return s == null ? true : _hex(s) == BigInt.one;
  }

  /// Local dev chains only: sends test ETH from the node's first unlocked
  /// account (Ganache, Hardhat and Anvil all provide funded accounts).
  static Future<String> requestTestEth(String to, {BigInt? amountWei}) async {
    final s = await status();
    if (!s.isLocalDevChain) {
      throw ChainException('Test ETH is only available on a local dev chain. Use a faucet for Sepolia.');
    }
    final accounts = await _rpc('eth_accounts', const []) as List<dynamic>;
    if (accounts.isEmpty) throw ChainException('The node has no unlocked accounts.');
    final value = amountWei ?? BigInt.from(10).pow(19);
    return await _rpc('eth_sendTransaction', [
      {'from': accounts.first, 'to': to, 'value': _toHex(value)}
    ]) as String;
  }

  /// Local dev chains only: raw access for tests and tooling.
  @visibleForTesting
  static Future<dynamic> rpc(String method, List<dynamic> params) => _rpc(method, params);
}
