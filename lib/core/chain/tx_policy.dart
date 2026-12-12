// What the CheeseKeeper agrees to sign (protocol 3) - the Dart twin of
// firmware/cheesekeeper/ck_eth.cpp.
//
// The device receives the exact unsigned transaction bytes, decodes them with
// a strict RLP parser and signs only a plain ETH transfer or an ERC-20
// transfer(recipient, amount) with an EIP-155 / EIP-1559 chain id. Anything
// else (contract calls, approvals, permits, contract creation, replayable
// pre-EIP-155 transactions, non-canonical encodings) is refused.
//
// The app uses this file twice: the in-app simulator enforces the same policy
// as the firmware, and before broadcasting the app checks that the summary the
// device reports matches what the user asked to send.
import 'dart:typed_data';

import '../crypto/ck_crypto.dart' show toHex;

const int maxTxBytes = 400;

class TxRejected implements Exception {
  TxRejected(this.code);

  /// `bad_tx` (malformed) or `unsupported_tx` (valid, but not signed).
  final String code;

  @override
  String toString() => 'TxRejected($code)';
}

/// The transaction as the device understands it.
/// The device's high-fee rule (firmware isHighFee): a network fee above
/// 0.01 ETH (10^16 wei) is signed only if BOOT is held.
final BigInt highFeeWei = BigInt.from(10).pow(16);
bool isHighFee(BigInt maxFee) => maxFee > highFeeWei;

class TxSummary {
  TxSummary({
    required this.type,
    required this.chainId,
    required this.nonce,
    required this.to,
    required this.token,
    required this.recipient,
    required this.amount,
    required this.maxFee,
  });

  /// 0 = legacy (EIP-155), 2 = EIP-1559.
  final int type;
  final BigInt chainId;
  final BigInt nonce;

  /// Transaction target, lower-case (the token contract for ERC-20).
  final String to;
  final bool token;

  /// Who receives the funds, lower-case.
  final String recipient;

  /// Wei, or token base units.
  final BigInt amount;

  /// gasLimit * (maxFeePerGas or gasPrice), in wei.
  final BigInt maxFee;

  Map<String, dynamic> toJson() => {
        'type': type,
        'chain': '$chainId',
        'nonce': '$nonce',
        'to': to,
        'token': token,
        'recipient': recipient,
        'amount': '$amount',
        'fee': '$maxFee',
      };

  factory TxSummary.fromJson(Map<String, dynamic> j) => TxSummary(
        type: j['type'] as int,
        chainId: BigInt.parse(j['chain'] as String),
        nonce: BigInt.parse(j['nonce'] as String),
        to: (j['to'] as String).toLowerCase(),
        token: j['token'] as bool,
        recipient: (j['recipient'] as String).toLowerCase(),
        amount: BigInt.parse(j['amount'] as String),
        maxFee: BigInt.parse(j['fee'] as String),
      );

  @override
  bool operator ==(Object other) =>
      other is TxSummary &&
      other.type == type &&
      other.chainId == chainId &&
      other.nonce == nonce &&
      other.to == to &&
      other.token == token &&
      other.recipient == recipient &&
      other.amount == amount &&
      other.maxFee == maxFee;

  @override
  int get hashCode => Object.hash(type, chainId, nonce, to, token, recipient, amount, maxFee);

  @override
  String toString() => toJson().toString();
}

final BigInt _u64Max = (BigInt.one << 64) - BigInt.one;
final BigInt _u256Max = (BigInt.one << 256) - BigInt.one;
const List<int> _transferSelector = [0xa9, 0x05, 0x9c, 0xbb];

class _Item {
  _Item(this.list, this.start, this.length);
  final bool list;
  final int start;
  final int length;
}

class _Reader {
  _Reader(this.b, this.pos, this.end);
  final Uint8List b;
  int pos;
  final int end;

  bool get atEnd => pos == end;

  static TxRejected get _bad => TxRejected('bad_tx');

  _Item item() {
    if (pos >= end) throw _bad;
    final x = b[pos++];
    if (x < 0x80) return _Item(false, pos - 1, 1);
    final list = x >= 0xc0;
    final n = x - (list ? 0xc0 : 0x80);
    int len;
    if (n <= 55) {
      len = n;
    } else {
      final ll = n - 55;
      if (ll > 2 || end - pos < ll || b[pos] == 0) throw _bad;
      len = 0;
      for (var i = 0; i < ll; i++) {
        len = (len << 8) | b[pos + i];
      }
      pos += ll;
      if (len < 56) throw _bad;
    }
    if (end - pos < len) throw _bad;
    if (!list && len == 1 && b[pos] < 0x80) throw _bad;
    final it = _Item(list, pos, len);
    pos += len;
    return it;
  }

  _Item string() {
    final it = item();
    if (it.list) throw _bad;
    return it;
  }

  BigInt uint() {
    final it = string();
    if (it.length > 32 || (it.length > 0 && b[it.start] == 0)) throw _bad;
    var v = BigInt.zero;
    for (var i = 0; i < it.length; i++) {
      v = (v << 8) | BigInt.from(b[it.start + i]);
    }
    return v;
  }

  BigInt u64() {
    final v = uint();
    if (v > _u64Max) throw _bad;
    return v;
  }
}

String _addr(Uint8List b, int start) => '0x${toHex(b.sublist(start, start + 20))}';

/// Decodes [tx] (the bytes whose keccak-256 gets signed) and applies the
/// signing policy. Throws [TxRejected].
TxSummary parseUnsignedTx(Uint8List tx) {
  if (tx.isEmpty || tx.length > maxTxBytes) throw TxRejected('bad_tx');
  int type;
  var start = 0;
  if (tx[0] == 0x02) {
    type = 2;
    start = 1;
  } else if (tx[0] >= 0xc0) {
    type = 0;
  } else if (tx[0] < 0x80) {
    throw TxRejected('unsupported_tx'); // other transaction types
  } else {
    throw TxRejected('bad_tx');
  }
  final outer = _Reader(tx, start, tx.length);
  final list = outer.item();
  if (!list.list || !outer.atEnd) throw TxRejected('bad_tx');
  final r = _Reader(tx, list.start, list.start + list.length);

  BigInt chainId, nonce, feePerGas, gasLimit, value;
  _Item to, data;
  if (type == 2) {
    chainId = r.u64();
    nonce = r.u64();
    r.uint(); // max priority fee
    feePerGas = r.uint();
    gasLimit = r.u64();
    to = r.string();
    value = r.uint();
    data = r.string();
    final accessList = r.item();
    if (!accessList.list || !r.atEnd) throw TxRejected('bad_tx');
    if (accessList.length != 0) throw TxRejected('unsupported_tx');
  } else {
    nonce = r.u64();
    feePerGas = r.uint();
    gasLimit = r.u64();
    to = r.string();
    value = r.uint();
    data = r.string();
    if (r.atEnd) throw TxRejected('unsupported_tx'); // pre-EIP-155: replayable
    chainId = r.u64();
    if (r.string().length != 0 || r.string().length != 0 || !r.atEnd) {
      throw TxRejected('bad_tx');
    }
  }
  if (chainId == BigInt.zero) throw TxRejected('unsupported_tx');
  if (to.length == 0) throw TxRejected('unsupported_tx'); // contract creation
  if (to.length != 20) throw TxRejected('bad_tx');
  final maxFee = gasLimit * feePerGas;
  if (maxFee > _u256Max) throw TxRejected('unsupported_tx');
  final target = _addr(tx, to.start);

  if (data.length == 0) {
    return TxSummary(
      type: type,
      chainId: chainId,
      nonce: nonce,
      to: target,
      token: false,
      recipient: target,
      amount: value,
      maxFee: maxFee,
    );
  }
  final d = tx.sublist(data.start, data.start + data.length);
  final isTransfer = d.length == 68 &&
      List.generate(4, (i) => d[i]).join(',') == _transferSelector.join(',') &&
      d.sublist(4, 16).every((b) => b == 0) &&
      value == BigInt.zero;
  if (!isTransfer) throw TxRejected('unsupported_tx');
  var amount = BigInt.zero;
  for (final b in d.sublist(36, 68)) {
    amount = (amount << 8) | BigInt.from(b);
  }
  return TxSummary(
    type: type,
    chainId: chainId,
    nonce: nonce,
    to: target,
    token: true,
    recipient: _addr(d, 16),
    amount: amount,
    maxFee: maxFee,
  );
}
