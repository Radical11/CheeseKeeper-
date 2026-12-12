// Turns an unsigned Ethereum transaction plus the CheeseKeeper's raw ECDSA
// signature (r||s over keccak256 of the payload) into a broadcastable raw
// transaction. The device signs the hash; the phone only adds the recovery
// id, normalises s (EIP-2) and RLP-encodes.
import 'dart:typed_data';

import 'package:web3dart/crypto.dart';
import 'package:web3dart/web3dart.dart';

class UnsignedTx {
  UnsignedTx(Transaction tx, this.chainId)
      : transaction = tx.copyWith(
          data: tx.data ?? Uint8List(0),
          value: tx.value ?? EtherAmount.zero(),
        ) {
    payload = transaction.getUnsignedSerialized(chainId: chainId);
    hash = keccak256(payload);
  }

  final Transaction transaction;
  final int chainId;
  late final Uint8List payload;
  late final Uint8List hash;
}

class DeviceSigner {
  DeviceSigner._();

  static final BigInt _n =
      BigInt.parse('fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141', radix: 16);
  static final BigInt _halfN = _n >> 1;

  /// Builds the raw transaction. [publicKey] is the wallet's 65-byte
  /// uncompressed key; it is used to find the recovery id and to check the
  /// device really signed with the wallet key.
  static Uint8List assemble(UnsignedTx tx, Uint8List signature, Uint8List publicKey) {
    final msg = recoverable(tx.hash, signature, publicKey);
    final v = tx.transaction.isEIP1559 ? msg.v - 27 : msg.v - 27 + tx.chainId * 2 + 35;
    final creds = _Presigned(
      EthereumAddress.fromPublicKey(publicKey.sublist(1)),
      tx.hash,
      MsgSignature(msg.r, msg.s, v),
    );
    final raw = signTransactionRaw(tx.transaction, creds, chainId: tx.chainId);
    return tx.transaction.isEIP1559 ? prependTransactionType(0x02, raw) : raw;
  }

  /// Converts r||s into an Ethereum signature (low s, v = 27/28).
  static MsgSignature recoverable(Uint8List hash, Uint8List signature, Uint8List publicKey) {
    if (signature.length != 64) throw ArgumentError('signature must be 64 bytes');
    final r = bytesToUnsignedInt(signature.sublist(0, 32));
    var s = bytesToUnsignedInt(signature.sublist(32));
    if (s > _halfN) s = _n - s; // EIP-2: only the low-s form is valid
    final expected = bytesToHex(publicKey.sublist(1));
    for (final v in [27, 28]) {
      final candidate = MsgSignature(r, s, v);
      try {
        if (bytesToHex(ecRecover(hash, candidate)).padLeft(128, '0') == expected) return candidate;
      } catch (_) {
        // not this recovery id
      }
    }
    throw StateError('The device signature does not match the wallet key.');
  }
}

class _Presigned extends CredentialsWithKnownAddress {
  _Presigned(this.address, this._hash, this._signature);

  @override
  final EthereumAddress address;
  final Uint8List _hash;
  final MsgSignature _signature;

  @override
  MsgSignature signToEcSignature(Uint8List payload, {int? chainId, bool isEIP1559 = false}) {
    if (bytesToHex(keccak256(payload)) != bytesToHex(_hash)) {
      throw StateError('Transaction changed after it was signed.');
    }
    return _signature;
  }

  @override
  Future<MsgSignature> signToSignature(Uint8List payload,
          {int? chainId, bool isEIP1559 = false}) async =>
      signToEcSignature(payload, chainId: chainId, isEIP1559: isEIP1559);
}
