// The ERC-4527 payloads MetaMask exchanges with a QR hardware wallet:
//
//   crypto-hdkey     the wallet's account key (m/44'/60'/0' with its chain
//                    code) - MetaMask derives the addresses from it
//   eth-sign-request what MetaMask wants signed
//   eth-signature    the answer
//
// Field numbers and CBOR tags follow the Blockchain Commons registry
// (BCR-2020-006/007) and EIP-4527, as implemented by
// @keystonehq/bc-ur-registry-eth, which MetaMask uses.
import 'dart:typed_data';

import 'cbor.dart';
import 'ur.dart';

const int _tagUuid = 37;
const int _tagKeypath = 304;

/// The extended public key of account m/44'/60'/0'. Public data: it lets
/// MetaMask derive this wallet's addresses, never sign.
class AccountKey {
  AccountKey({
    required this.publicKey,
    required this.chainCode,
    required this.parentFingerprint,
    required this.masterFingerprint,
  }) {
    if (publicKey.length != 33 || chainCode.length != 32) throw ArgumentError('bad account key');
  }

  final Uint8List publicKey; // compressed secp256k1
  final Uint8List chainCode;
  final int parentFingerprint; // of m/44'/60'
  final int masterFingerprint; // of m: identifies this wallet

  static const String path = "m/44'/60'/0'";

  /// The one account the CheeseKeeper holds.
  static const String walletPath = "m/44'/60'/0'/0/0";

  Map<String, dynamic> toJson() => {
        'pub': _hex(publicKey),
        'cc': _hex(chainCode),
        'pfp': parentFingerprint,
        'mfp': masterFingerprint,
      };

  factory AccountKey.fromJson(Map<String, dynamic> j) => AccountKey(
        publicKey: _unhex(j['pub'] as String),
        chainCode: _unhex(j['cc'] as String),
        parentFingerprint: j['pfp'] as int,
        masterFingerprint: j['mfp'] as int,
      );

  String get fingerprintHex => masterFingerprint.toRadixString(16).padLeft(8, '0');
}

/// The QR code MetaMask scans to add this wallet ("account.standard": it
/// lists m/44'/60'/0'/0/i and the user picks account 1).
UR accountUr(AccountKey key, {String name = 'CheeseKeeper'}) {
  final map = <int, Object?>{
    3: key.publicKey,
    4: key.chainCode,
    6: CborTag(_tagKeypath, {
      1: [44, true, 60, true, 0, true],
      2: key.masterFingerprint,
      3: 3,
    }),
    7: CborTag(_tagKeypath, {
      1: [0, false, <Object>[], false],
    }),
    8: key.parentFingerprint,
    9: name,
    10: 'account.standard',
  };
  return UR('crypto-hdkey', cborEncode(map));
}

enum EthDataType {
  transaction(1), // legacy RLP transaction (EIP-155 payload)
  typedData(2), // EIP-712
  personalMessage(3), // EIP-191
  typedTransaction(4); // EIP-2718 envelope, e.g. EIP-1559

  const EthDataType(this.code);
  final int code;
}

class EthSignRequest {
  EthSignRequest({
    required this.requestId,
    required this.signData,
    required this.dataType,
    this.chainId,
    this.path,
    this.sourceFingerprint,
    this.address,
    this.origin,
  });

  final Uint8List requestId; // 16-byte UUID
  final Uint8List signData;
  final EthDataType dataType;
  final int? chainId;
  final String? path; // e.g. m/44'/60'/0'/0/0
  final int? sourceFingerprint;
  final Uint8List? address;
  final String? origin;

  String get requestIdText {
    final h = _hex(requestId);
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  /// Parses MetaMask's request. Throws [UrException] for anything that is
  /// not a well-formed eth-sign-request.
  static EthSignRequest fromUR(UR ur) {
    if (ur.type != 'eth-sign-request') {
      throw UrException(ur.type == 'crypto-hdkey' || ur.type == 'crypto-account'
          ? 'That is an account code. Scan the code MetaMask shows when it asks for a signature.'
          : 'This QR code is not a MetaMask signing request (${ur.type}).');
    }
    final Object? m;
    try {
      m = cborDecode(ur.cbor);
    } on CborException catch (e) {
      throw UrException('The request is damaged: ${e.message}.');
    } on FormatException {
      throw UrException('The request is damaged (text).');
    }
    if (m is! Map) throw UrException('The request is damaged (layout).');
    final id = m[1];
    final data = m[2];
    final type = m[3];
    if (id is! CborTag || id.tag != _tagUuid || id.value is! Uint8List || (id.value as Uint8List).length != 16) {
      throw UrException('The request has no valid request ID.');
    }
    if (data is! Uint8List || data.isEmpty) throw UrException('The request has nothing to sign.');
    if (type is! int) throw UrException('The request does not say what it is.');
    final dataType = EthDataType.values.where((t) => t.code == type).firstOrNull;
    if (dataType == null) throw UrException('Unknown request type $type.');
    final chain = m[4];
    if (chain != null && (chain is! int || chain <= 0)) throw UrException('The request has an invalid chain ID.');
    String? path;
    int? xfp;
    final kp = m[5];
    if (kp != null) {
      if (kp is! CborTag || kp.tag != _tagKeypath || kp.value is! Map) throw UrException('The request has an invalid key path.');
      final km = kp.value as Map;
      path = _pathOf(km[1]);
      final f = km[2];
      if (f != null && (f is! int || f < 0 || f > 0xFFFFFFFF)) throw UrException('The request has an invalid wallet fingerprint.');
      xfp = f as int?;
    }
    final addr = m[6];
    if (addr != null && (addr is! Uint8List || addr.length != 20)) throw UrException('The request has an invalid address.');
    final origin = m[7];
    return EthSignRequest(
      requestId: id.value as Uint8List,
      signData: data,
      dataType: dataType,
      chainId: chain as int?,
      path: path,
      sourceFingerprint: xfp,
      address: addr as Uint8List?,
      origin: origin is String ? origin : null,
    );
  }

  static String _pathOf(Object? comps) {
    if (comps is! List || comps.length.isOdd || comps.length > 20) throw UrException('The request has an invalid key path.');
    final parts = <String>['m'];
    for (var i = 0; i < comps.length; i += 2) {
      final index = comps[i], hardened = comps[i + 1];
      if (hardened is! bool) throw UrException('The request has an invalid key path.');
      if (index is int && index >= 0 && index < 0x80000000) {
        parts.add('$index${hardened ? "'" : ''}');
      } else {
        throw UrException('The request has an invalid key path.');
      }
    }
    return parts.join('/');
  }
}

/// The answer MetaMask scans: the request ID and r || s || v.
UR ethSignatureUr(Uint8List requestId, Uint8List signature) {
  if (requestId.length != 16) throw ArgumentError('request id');
  return UR('eth-signature', cborEncode(<int, Object?>{1: CborTag(_tagUuid, requestId), 2: signature}));
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String h) {
  final s = h.startsWith('0x') ? h.substring(2) : h;
  return Uint8List.fromList([for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);
}
