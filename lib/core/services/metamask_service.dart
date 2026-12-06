// CheeseKeeper as MetaMask's QR hardware wallet (ERC-4527).
//
// MetaMask keeps the account list and talks to the blockchain; it never has
// the key. When it needs a signature it shows an eth-sign-request QR code;
// this phone scans it, checks it is a payment from this wallet, and hands
// the unsigned transaction to the CheeseKeeper - which decodes it itself,
// applies its payee memory, lookalike guard and cooling-off, and signs only
// after the password and a BOOT press. The phone then shows the
// eth-signature QR code for MetaMask to scan and broadcast.
//
// The QR code is untrusted input: anyone can show the phone a code. It can
// only ever lead to a payment the device's owner reads on the device and
// confirms with the button.
import 'dart:typed_data';

import 'package:web3dart/crypto.dart' show keccak256;

import '../chain/tx_policy.dart';
import '../crypto/ck_crypto.dart';
import '../device/ck_protocol.dart';
import '../qr/eth_qr.dart';
import '../qr/ur.dart';
import '../wallet/device_signer.dart';
import 'wallet_service.dart';

/// Why a MetaMask request was not passed to the device. [message] is for
/// the user.
class MetaMaskRefusal implements Exception {
  MetaMaskRefusal(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

class MetaMaskSigned {
  MetaMaskSigned({required this.ur, required this.txHash, required this.summary});

  /// The eth-signature QR code text.
  final String ur;

  /// The hash the transaction will have once MetaMask broadcasts it.
  final String txHash;
  final TxSummary summary;
}

class MetaMaskService {
  MetaMaskService._();

  /// The account QR code MetaMask scans to add this wallet.
  static String accountQr(WalletRecord record) {
    final account = record.account;
    if (account == null) {
      throw MetaMaskRefusal('no_account_key', 'This wallet has no account key for MetaMask yet.');
    }
    if (!WalletService.accountMatches(account, record.publicKey)) {
      throw MetaMaskRefusal('account_mismatch', 'The stored account key does not match this wallet.');
    }
    return urEncode(accountUr(account));
  }

  /// Checks MetaMask's request against this wallet and decodes the payment
  /// with the app's own copy of the device policy. Returns what the device
  /// must report back. Throws [MetaMaskRefusal].
  static TxSummary check(WalletRecord record, EthSignRequest req) {
    switch (req.dataType) {
      case EthDataType.personalMessage:
      case EthDataType.typedData:
        throw MetaMaskRefusal(
            'unsupported_message',
            'MetaMask asked to sign a message, not a payment. CheeseKeeper signs only payments it '
                'can show you in full: signed messages are how many phishing sites take over '
                'wallets (token permits, "log in" requests that are really approvals).');
      case EthDataType.transaction:
      case EthDataType.typedTransaction:
        break;
    }
    final account = record.account;
    if (req.sourceFingerprint != null && account != null && req.sourceFingerprint != account.masterFingerprint) {
      throw MetaMaskRefusal(
          'wrong_wallet',
          'This request was made for a different hardware wallet (fingerprint '
              '${req.sourceFingerprint!.toRadixString(16).padLeft(8, '0')}, this one is '
              '${account.fingerprintHex}).');
    }
    if (req.path != null && req.path != AccountKey.walletPath) {
      throw MetaMaskRefusal(
          'wrong_account',
          'MetaMask asked for account ${req.path}. Your CheeseKeeper holds account 1 '
              '(${AccountKey.walletPath}) only: in MetaMask, send from "CheeseKeeper 1".');
    }
    if (req.address != null && toHex(req.address!) != record.address.toLowerCase().substring(2)) {
      throw MetaMaskRefusal('wrong_account', 'This request is for a different address than this wallet.');
    }
    final typed = req.signData.isNotEmpty && req.signData[0] < 0x7f;
    if (typed != (req.dataType == EthDataType.typedTransaction)) {
      throw MetaMaskRefusal('bad_tx', 'The request is inconsistent (transaction type).');
    }
    final TxSummary summary;
    try {
      summary = parseUnsignedTx(req.signData);
    } on TxRejected catch (e) {
      throw MetaMaskRefusal(
          e.code,
          e.code == 'unsupported_tx'
              ? 'This is not a plain payment (it calls a contract, approves spending, or uses '
                  'features CheeseKeeper does not sign). CheeseKeeper signs ETH and token '
                  'transfers it can show you in full, nothing else.'
              : CkDeviceException(e.code).message);
    }
    if (req.chainId != null && BigInt.from(req.chainId!) != summary.chainId) {
      throw MetaMaskRefusal('bad_tx', 'The request names chain ${req.chainId} but the transaction is for chain ${summary.chainId}.');
    }
    return summary;
  }

  /// Has the CheeseKeeper sign the request (password + BOOT press) and
  /// returns the eth-signature QR code for MetaMask.
  static Future<MetaMaskSigned> sign({
    required CkClient client,
    required WalletRecord record,
    required String password,
    required EthSignRequest request,
    void Function(int timeoutMs)? onButton,
  }) async {
    final expected = check(record, request);
    final signed = await WalletService.signTransaction(
      client: client,
      record: record,
      password: password,
      transaction: request.signData,
      onButton: onButton,
    );
    if (signed.summary != expected) throw CkDeviceException('device_mismatch');
    final hash = keccak256(request.signData);
    // Low s (EIP-2) and the recovery id; also proves the wallet key signed.
    final sig = DeviceSigner.recoverable(hash, signed.signature, record.publicKey);
    final recId = sig.v - 27;
    final typed = expected.type != 0;
    final v = typed ? BigInt.from(recId) : expected.chainId * BigInt.two + BigInt.from(35 + recId);
    final r = _fixed(sig.r), s = _fixed(sig.s);
    final signature = Uint8List.fromList([...r, ...s, ..._uint(v, minLength: 1)]);
    final ur = urEncode(ethSignatureUr(request.requestId, signature));
    return MetaMaskSigned(
      ur: ur,
      txHash: '0x${toHex(keccak256(_signedTx(request.signData, typed, v, sig.r, sig.s)))}',
      summary: expected,
    );
  }

  // --------------------------------------------------------------- RLP --
  // Enough RLP to turn the unsigned payload into the signed transaction, so
  // the phone knows the hash MetaMask will broadcast under.

  static Uint8List _signedTx(Uint8List payload, bool typed, BigInt v, BigInt r, BigInt s) {
    final body = typed ? payload.sublist(1) : payload;
    var items = _listItems(body);
    if (!typed) items = items.sublist(0, 6); // drop chainId, 0, 0
    final signedItems = [...items, _rlpBytes(_uint(v)), _rlpBytes(_uint(r)), _rlpBytes(_uint(s))];
    final list = _rlpList(signedItems);
    return typed ? Uint8List.fromList([payload[0], ...list]) : list;
  }

  static List<Uint8List> _listItems(Uint8List b) {
    var pos = 0;
    (int, int) header(int at) {
      final x = b[at];
      if (x < 0x80) return (at, 1);
      if (x < 0xb8) return (at + 1, x - 0x80);
      if (x < 0xc0) {
        final ll = x - 0xb7;
        return (at + 1 + ll, _be(b, at + 1, ll));
      }
      if (x < 0xf8) return (at + 1, x - 0xc0);
      final ll = x - 0xf7;
      return (at + 1 + ll, _be(b, at + 1, ll));
    }

    final (start, len) = header(pos);
    if (b[0] < 0xc0 || start + len != b.length) throw StateError('not an RLP list');
    pos = start;
    final out = <Uint8List>[];
    while (pos < b.length) {
      final (s, l) = header(pos);
      final end = b[pos] < 0x80 ? pos + 1 : s + l;
      out.add(b.sublist(pos, end));
      pos = end;
    }
    return out;
  }

  static int _be(Uint8List b, int at, int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | b[at + i];
    }
    return v;
  }

  static Uint8List _uint(BigInt v, {int minLength = 0}) {
    final bytes = <int>[];
    var x = v;
    while (x > BigInt.zero) {
      bytes.insert(0, (x & BigInt.from(0xFF)).toInt());
      x >>= 8;
    }
    while (bytes.length < minLength) {
      bytes.insert(0, 0);
    }
    return Uint8List.fromList(bytes);
  }

  static Uint8List _fixed(BigInt v) => _uint(v, minLength: 32);

  static Uint8List _rlpBytes(Uint8List b) {
    if (b.length == 1 && b[0] < 0x80) return b;
    return Uint8List.fromList([..._rlpHeader(0x80, b.length), ...b]);
  }

  static Uint8List _rlpList(List<Uint8List> items) {
    final body = [for (final i in items) ...i];
    return Uint8List.fromList([..._rlpHeader(0xc0, body.length), ...body]);
  }

  static List<int> _rlpHeader(int base, int len) {
    if (len <= 55) return [base + len];
    final l = _uint(BigInt.from(len));
    return [base + 55 + l.length, ...l];
  }
}
