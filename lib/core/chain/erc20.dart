// Minimal ERC-20 support: the calls a wallet needs (balanceOf, symbol, name,
// decimals) and the transfer call data. Encoded by hand: four functions do
// not justify a JSON ABI parser.
import 'dart:convert';
import 'dart:typed_data';

import 'package:web3dart/crypto.dart';

class TokenInfo {
  const TokenInfo({
    required this.address,
    required this.symbol,
    required this.decimals,
    this.name,
    this.builtIn = false,
  });

  /// EIP-55 checksummed contract address.
  final String address;
  final String symbol;
  final int decimals;
  final String? name;
  final bool builtIn;

  Map<String, dynamic> toJson() =>
      {'address': address, 'symbol': symbol, 'decimals': decimals, if (name != null) 'name': name};

  factory TokenInfo.fromJson(Map<String, dynamic> j) => TokenInfo(
        address: j['address'] as String,
        symbol: j['symbol'] as String,
        decimals: j['decimals'] as int,
        name: j['name'] as String?,
      );
}

class Erc20 {
  Erc20._();

  static const balanceOfSelector = '70a08231';
  static const transferSelector = 'a9059cbb';
  static const symbolSelector = '95d89b41';
  static const nameSelector = '06fdde03';
  static const decimalsSelector = '313ce567';

  /// Well-known tokens per chain id. Addresses are the issuers' official
  /// deployments (Circle, Tether, MakerDAO).
  static const Map<int, List<TokenInfo>> builtIn = {
    1: [
      TokenInfo(
          address: '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
          symbol: 'USDC',
          decimals: 6,
          name: 'USD Coin',
          builtIn: true),
      TokenInfo(
          address: '0xdAC17F958D2ee523a2206206994597C13D831ec7',
          symbol: 'USDT',
          decimals: 6,
          name: 'Tether USD',
          builtIn: true),
      TokenInfo(
          address: '0x6B175474E89094C44Da98b954EedeAC495271d0F',
          symbol: 'DAI',
          decimals: 18,
          name: 'Dai Stablecoin',
          builtIn: true),
    ],
    11155111: [
      TokenInfo(
          address: '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238',
          symbol: 'USDC',
          decimals: 6,
          name: 'USD Coin (Sepolia)',
          builtIn: true),
    ],
  };

  static String _word(String hexNoPrefix) => hexNoPrefix.padLeft(64, '0');

  static String _addr(String address) {
    final a = address.toLowerCase().replaceFirst('0x', '');
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(a)) throw ArgumentError('bad address $address');
    return _word(a);
  }

  static String _uint(BigInt v) {
    if (v.isNegative || v.bitLength > 256) throw ArgumentError('uint256 out of range');
    return _word(v.toRadixString(16));
  }

  static String balanceOfData(String owner) => '0x$balanceOfSelector${_addr(owner)}';

  static Uint8List transferData(String to, BigInt amount) =>
      hexToBytes('$transferSelector${_addr(to)}${_uint(amount)}');

  /// Recognises transfer(address,uint256) call data. Returns null otherwise.
  static ({String to, BigInt amount})? decodeTransfer(Uint8List data) {
    if (data.length != 4 + 64) return null;
    final hex = bytesToHex(data);
    if (!hex.startsWith(transferSelector)) return null;
    final toWord = hex.substring(8, 72);
    if (!toWord.startsWith('0' * 24)) return null;
    return (to: '0x${toWord.substring(24)}', amount: BigInt.parse(hex.substring(72), radix: 16));
  }

  static BigInt decodeUint(String result) {
    final h = result.replaceFirst('0x', '');
    if (h.isEmpty) throw const FormatException('empty result (not a contract?)');
    return BigInt.parse(h.length > 64 ? h.substring(0, 64) : h, radix: 16);
  }

  /// Decodes an ABI `string` return value, or a bytes32 (older tokens such
  /// as MKR return their symbol that way).
  static String decodeString(String result) {
    final h = result.replaceFirst('0x', '');
    if (h.isEmpty) throw const FormatException('empty result (not a contract?)');
    if (h.length == 64) {
      final bytes = hexToBytes(h).takeWhile((b) => b != 0).toList();
      return utf8.decode(bytes, allowMalformed: true);
    }
    if (h.length < 128) throw const FormatException('unexpected string encoding');
    final offset = BigInt.parse(h.substring(0, 64), radix: 16).toInt() * 2;
    final len = BigInt.parse(h.substring(offset, offset + 64), radix: 16).toInt();
    final start = offset + 64;
    if (len > 256 || start + len * 2 > h.length) throw const FormatException('string too long');
    return utf8.decode(hexToBytes(h.substring(start, start + len * 2)), allowMalformed: true);
  }

  /// Keeps a token symbol displayable and unambiguous.
  static String cleanSymbol(String s) {
    final t = s.replaceAll(RegExp(r'[^\x21-\x7E]'), '').trim();
    return t.length > 11 ? t.substring(0, 11) : t;
  }
}
