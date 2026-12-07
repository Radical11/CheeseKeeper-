// Cryptography shared by the app and the CheeseKeeper device (protocol 4).
//
// Password keys (phone):
//   P = PBKDF2-HMAC-SHA256(password, salt16, iterations)
//   with a phone key share (protocol 4, see PhoneShare):
//     Q = HMAC_phone(HMAC(P, "ck-share-in-v4"))   computed inside the phone's
//                                                secure hardware, key never leaves it
//     P = HMAC(P, "ck-share-v4" || Q)
//   A = HMAC(P, "ck-auth-v3")     proves the password to the device
//   U = HMAC(P, "ck-unwrap-v3")   lets the device decrypt the wallet key
// So with a share, someone who copies the device's flash cannot test password
// guesses offline: every guess needs this phone's secure hardware.
//
// Device (ESP32), at pairing:
//   S = 32 random bytes
//   K = HMAC(U, "ck-wrap-v3" || S)
//   stored: A, S, AES-256-GCM(K, wallet private key)
// So the stored wallet key needs the password AND the device to open, and
// it is only ever opened inside the device, for one signature.
//
// Session (every connection): ephemeral ECDH P-256 mixed with the device's
// long-term identity key (pinned by the phone at pairing) and, once paired,
// with the phone's pairing key (so only that phone gets in), HKDF-SHA256,
// AES-256-GCM per message with sequence-number nonces. See docs/PROTOCOL.md.
//
// The labels below must match firmware/cheesekeeper/ck_core.cpp.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:pointycastle/export.dart';
import 'package:web3dart/crypto.dart' as eth;

import '../qr/eth_qr.dart' show AccountKey;

const String labelAuth = 'ck-auth-v3';
const String labelUnwrap = 'ck-unwrap-v3';
const String labelVerify = 'ck-verify-v3';
const String labelSign = 'ck-sign-v3';
const String labelWipe = 'ck-wipe-v3';
const String labelWrap = 'ck-wrap-v3';
const String labelWrappedKeyAad = 'ck-wkey-v3';
const String labelHello = 'ck-hello-v3';
const String labelSession = 'ck-session-v3';
const String labelConfirm = 'ck-confirm-v3';
const String labelMessageAad = 'ck-msg-v3';
const String labelPolicy = 'ck-policy-v4';
const String labelPayees = 'ck-payees-v4';
const String labelLog = 'ck-log-v4';
const String labelShareIn = 'ck-share-in-v4';
const String labelShare = 'ck-share-v4';
const String labelSeed = 'ck-seed-v4';

/// PBKDF2 iterations for new wallets (OWASP 2023 guidance for
/// PBKDF2-HMAC-SHA256). Stored with each wallet, so it can change later.
const int defaultKdfIterations = 600000;

final Random _rng = Random.secure();

Uint8List randomBytes(int length) =>
    Uint8List.fromList(List<int>.generate(length, (_) => _rng.nextInt(256)));

SecureRandom _secureRandom() =>
    FortunaRandom()..seed(KeyParameter(randomBytes(32)));

Uint8List hmacSha256(List<int> key, List<int> message) {
  final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(Uint8List.fromList(key)));
  return mac.process(Uint8List.fromList(message));
}

/// HMAC(key, utf8(label) || data) — the construction used for every derived
/// value and proof in the protocol.
Uint8List labelledMac(List<int> key, String label, [List<int> data = const []]) =>
    hmacSha256(key, [...utf8.encode(label), ...data]);

/// HKDF-SHA256 (RFC 5869).
Uint8List hkdf(List<int> salt, List<int> ikm, List<int> info, int length) {
  final prk = hmacSha256(salt, ikm);
  final out = BytesBuilder();
  var t = <int>[];
  for (var i = 1; out.length < length; i++) {
    t = hmacSha256(prk, [...t, ...info, i]);
    out.add(t);
  }
  wipe(prk);
  return Uint8List.fromList(out.takeBytes().sublist(0, length));
}

/// AES-256-GCM. Encrypt returns ciphertext||tag; decrypt takes it and throws
/// [InvalidCipherTextException] if the tag does not verify.
Uint8List aesGcm(bool encrypt, Uint8List key, Uint8List nonce, Uint8List aad, Uint8List input) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, aad));
  return cipher.process(input);
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Overwrites a buffer that held secret material. Best effort: a read-only
/// view (e.g. bytes straight from a platform channel) cannot be cleared, and
/// failing the operation over that would be worse.
void wipe(List<int>? bytes) {
  if (bytes == null) return;
  try {
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = 0;
    }
  } on UnsupportedError {
    // read-only view: nothing we can do from Dart
  }
}

String toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List fromHex(String hex) {
  var h = hex.trim();
  if (h.startsWith('0x') || h.startsWith('0X')) h = h.substring(2);
  if (h.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(h)) {
    throw const FormatException('invalid hex');
  }
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}

/// Big-endian 32-byte encoding of a non-negative integer.
Uint8List bigIntTo32(BigInt v) {
  final out = Uint8List(32);
  var x = v;
  for (var i = 31; i >= 0; i--) {
    out[i] = (x & BigInt.from(0xff)).toInt();
    x = x >> 8;
  }
  return out;
}

BigInt _bytesToBigInt(List<int> b) =>
    b.fold(BigInt.zero, (acc, x) => (acc << 8) | BigInt.from(x));

// ------------------------------------------------------------------ P-256 --

final ECDomainParameters _p256 = ECDomainParameters('secp256r1');

class P256KeyPair {
  P256KeyPair(this.privateKey, this.publicKey);

  /// Rebuilds a key pair from its private scalar.
  factory P256KeyPair.fromPrivate(Uint8List privateKey) {
    final d = _bytesToBigInt(privateKey);
    if (d == BigInt.zero || d >= _p256.n) throw const FormatException('bad P-256 key');
    final q = (_p256.G * d)!;
    return P256KeyPair(Uint8List.fromList(privateKey), Uint8List.fromList(q.getEncoded(false)));
  }

  final Uint8List privateKey; // 32-byte scalar
  final Uint8List publicKey; // 65-byte uncompressed point
  void dispose() => wipe(privateKey);
}

P256KeyPair p256Generate() {
  final gen = ECKeyGenerator()
    ..init(ParametersWithRandom(ECKeyGeneratorParameters(_p256), _secureRandom()));
  final pair = gen.generateKeyPair();
  final priv = pair.privateKey as ECPrivateKey;
  final pub = pair.publicKey as ECPublicKey;
  return P256KeyPair(bigIntTo32(priv.d!), Uint8List.fromList(pub.Q!.getEncoded(false)));
}

ECPoint _decodeP256(Uint8List bytes) {
  if (bytes.length != 65 || bytes[0] != 4) throw const FormatException('bad P-256 point');
  final q = _p256.curve.decodePoint(bytes);
  if (q == null || q.isInfinity) throw const FormatException('bad P-256 point');
  final x = q.x!, y = q.y!;
  // Reject points that are not on the curve (invalid-curve attacks).
  if (y * y != x * x * x + _p256.curve.a! * x + _p256.curve.b!) {
    throw const FormatException('point not on P-256');
  }
  return q;
}

/// Raw ECDH: the 32-byte x-coordinate of priv * peer.
Uint8List p256Ecdh(Uint8List privateKey, Uint8List peerPublic) {
  final agreement = ECDHBasicAgreement()
    ..init(ECPrivateKey(_bytesToBigInt(privateKey), _p256));
  final z = agreement.calculateAgreement(ECPublicKey(_decodeP256(peerPublic), _p256));
  return bigIntTo32(z);
}

// ---------------------------------------------------------------- secp256k1 --

/// Uncompressed secp256k1 public key (04||X||Y) of an Ethereum private key.
Uint8List ethPublicKey(Uint8List privateKey) =>
    Uint8List.fromList([4, ...eth.privateKeyBytesToPublic(privateKey)]);

// ---------------------------------------------------------- password keys --

/// Keys derived from the user's password.
class PasswordKeys {
  PasswordKeys._(this.authKey, this.unwrapKey);

  /// A: provisioned onto the device; used to answer its challenges.
  final Uint8List authKey;

  /// U: sent (inside the encrypted session) with each signing request so
  /// the device can open the wallet key.
  final Uint8List unwrapKey;

  static Uint8List _pbkdf2(String password, Uint8List salt, int iterations) {
    final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    return kdf.process(Uint8List.fromList(utf8.encode(password)));
  }

  static PasswordKeys _fromP(Uint8List p) =>
      PasswordKeys._(labelledMac(p, labelAuth), labelledMac(p, labelUnwrap));

  /// [share], if given, is the phone's secret function (see PhoneShare.mac).
  static PasswordKeys deriveSync(String password, Uint8List salt, int iterations,
      {Uint8List Function(Uint8List input)? share}) {
    final p = _pbkdf2(password, salt, iterations);
    try {
      if (share == null) return _fromP(p);
      final input = labelledMac(p, labelShareIn);
      final q = share(input);
      final p2 = labelledMac(p, labelShare, q);
      wipe(q);
      final keys = _fromP(p2);
      wipe(p2);
      return keys;
    } finally {
      wipe(p);
    }
  }

  /// Runs PBKDF2 on a background isolate so the UI stays responsive, then
  /// (with a phone key share) has the phone's secure hardware mix in its
  /// secret.
  static Future<PasswordKeys> derive(String password, Uint8List salt, int iterations,
      {Future<Uint8List> Function(Uint8List input)? share}) async {
    final p = await compute(_pbkdf2Isolate, [password, salt, iterations]);
    try {
      if (share == null) return _fromP(p);
      final input = labelledMac(p, labelShareIn);
      final q = await share(input);
      wipe(input);
      final p2 = labelledMac(p, labelShare, q);
      wipe(q);
      final keys = _fromP(p2);
      wipe(p2);
      return keys;
    } finally {
      wipe(p);
    }
  }

  static Uint8List _pbkdf2Isolate(List<Object> args) =>
      _pbkdf2(args[0] as String, args[1] as Uint8List, args[2] as int);

  void dispose() {
    wipe(authKey);
    wipe(unwrapKey);
  }
}

/// Proof that we know A, bound to one device challenge (and, for signing,
/// to the exact hash being signed).
Uint8List challengeProof(Uint8List authKey, String label, Uint8List nonce,
        [List<int> extra = const []]) =>
    labelledMac(authKey, label, [...nonce, ...extra]);

// ---------------------------------------------------------------- session --

class SessionException implements Exception {
  SessionException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Keys for one encrypted connection. Each side encrypts with its own key
/// and a strictly increasing sequence number, so messages cannot be
/// replayed, reordered or reflected.
class SecureSession {
  SecureSession._(this._sendKey, this._recvKey, this._sendDir, this._recvDir);

  final Uint8List _sendKey;
  final Uint8List _recvKey;
  final List<int> _sendDir;
  final List<int> _recvDir;
  int _sendSeq = 0;
  int _recvSeq = 0;

  static const _phoneToDevice = [0x63, 0x6b, 0x70, 0x64]; // "ckpd"
  static const _deviceToPhone = [0x63, 0x6b, 0x64, 0x70]; // "ckdp"
  static final Uint8List _aad = Uint8List.fromList(utf8.encode(labelMessageAad));

  /// Phone side of the handshake. Throws [SessionException] if the device
  /// cannot prove it holds the identity key it claims (or, for a paired
  /// device, if it was paired with a different phone key than [pairing]).
  static SecureSession phone({
    required P256KeyPair ephemeral,
    required Uint8List deviceEphemeral,
    required Uint8List deviceIdentity,
    required Uint8List confirmation,
    P256KeyPair? pairing,
  }) {
    final z = Uint8List.fromList([
      ...p256Ecdh(ephemeral.privateKey, deviceEphemeral),
      ...p256Ecdh(ephemeral.privateKey, deviceIdentity),
      if (pairing != null) ...p256Ecdh(pairing.privateKey, deviceEphemeral),
    ]);
    final okm =
        _schedule(ephemeral.publicKey, deviceEphemeral, deviceIdentity, pairing?.publicKey, z);
    final expected = labelledMac(okm.sublist(64, 96), labelConfirm);
    if (!constantTimeEquals(expected, confirmation)) {
      throw SessionException('The device failed the session handshake.');
    }
    return SecureSession._(okm.sublist(0, 32), okm.sublist(32, 64), _phoneToDevice, _deviceToPhone);
  }

  /// Device side (used by the in-app simulator). [phonePairing] is the
  /// pairing key of the paired phone (null while the device is empty).
  /// Returns the session and the confirmation MAC to send back.
  static (SecureSession, Uint8List) device({
    required Uint8List phoneEphemeral,
    required P256KeyPair ephemeral,
    required P256KeyPair identity,
    Uint8List? phonePairing,
  }) {
    final z = Uint8List.fromList([
      ...p256Ecdh(ephemeral.privateKey, phoneEphemeral),
      ...p256Ecdh(identity.privateKey, phoneEphemeral),
      if (phonePairing != null) ...p256Ecdh(ephemeral.privateKey, phonePairing),
    ]);
    final okm =
        _schedule(phoneEphemeral, ephemeral.publicKey, identity.publicKey, phonePairing, z);
    final conf = labelledMac(okm.sublist(64, 96), labelConfirm);
    return (
      SecureSession._(okm.sublist(32, 64), okm.sublist(0, 32), _deviceToPhone, _phoneToDevice),
      conf
    );
  }

  static Uint8List _schedule(
      Uint8List phoneEph, Uint8List devEph, Uint8List devId, Uint8List? phonePairing, Uint8List z) {
    final th = labelledMac(utf8.encode(labelHello), '',
        [...phoneEph, ...devEph, ...devId, if (phonePairing != null) ...phonePairing]);
    final okm = hkdf(th, z, utf8.encode(labelSession), 96);
    wipe(z);
    return okm;
  }

  static Uint8List _nonce(List<int> dir, int seq) {
    final n = Uint8List(12)..setAll(0, dir);
    n[8] = (seq >> 24) & 0xff;
    n[9] = (seq >> 16) & 0xff;
    n[10] = (seq >> 8) & 0xff;
    n[11] = seq & 0xff;
    return n;
  }

  /// Wraps one JSON line for the wire: {"s": seq, "c": hex(ct||tag)}.
  String seal(String json) {
    final ct = aesGcm(true, _sendKey, _nonce(_sendDir, _sendSeq),
        _aad, Uint8List.fromList(utf8.encode(json)));
    final line = jsonEncode({'s': _sendSeq, 'c': toHex(ct)});
    _sendSeq++;
    return line;
  }

  /// Opens a sealed line. Throws [SessionException] on any tampering, replay
  /// or reordering.
  String open(Map<String, dynamic> sealed) {
    final seq = sealed['s'];
    final c = sealed['c'];
    if (seq is! int || c is! String || seq != _recvSeq) {
      throw SessionException('Out-of-order or replayed message.');
    }
    try {
      final plain = aesGcm(false, _recvKey, _nonce(_recvDir, seq), _aad, fromHex(c));
      _recvSeq++;
      return utf8.decode(plain);
    } on InvalidCipherTextException {
      throw SessionException('Message failed authentication.');
    } on ArgumentError {
      throw SessionException('Message failed authentication.');
    } on FormatException {
      throw SessionException('Malformed message.');
    }
  }

  void dispose() {
    wipe(_sendKey);
    wipe(_recvKey);
  }
}

/// Proof for a cooling-off policy change: bound to the new delay (minutes,
/// big-endian 32-bit), like the device checks it.
Uint8List policyProof(Uint8List authKey, Uint8List nonce, int minutes) =>
    challengeProof(authKey, labelPolicy, nonce,
        [(minutes >> 24) & 0xff, (minutes >> 16) & 0xff, (minutes >> 8) & 0xff, minutes & 0xff]);

// ----------------------------------------------------------- signing log --

/// Start of a wallet's signing log: keccak256("ck-log-v4" || wallet key).
Uint8List logGenesis(Uint8List walletPublicKey) =>
    eth.keccak256(Uint8List.fromList([...utf8.encode(labelLog), ...walletPublicKey]));

/// Log head after signature number [n] (1, 2, ...) over [signedHash]:
/// keccak256("ck-log-v4" || previous head || n (big-endian 32-bit) || hash).
Uint8List logNext(Uint8List head, int n, Uint8List signedHash) => eth.keccak256(Uint8List.fromList([
      ...utf8.encode(labelLog),
      ...head,
      (n >> 24) & 0xff,
      (n >> 16) & 0xff,
      (n >> 8) & 0xff,
      n & 0xff,
      ...signedHash,
    ]));

/// The log head as the device screen shows it: first 4 bytes, "9F2C1A3B".
String logShort(Uint8List head) => toHex(head.sublist(0, 4)).toUpperCase();

// ------------------------------------------------------------- lookalikes --

/// The device's lookalike rule (firmware ck_core.cpp lookalikeScore): [a]
/// shares at least 3 leading and 3 trailing hex digits with [known], or 8 at
/// the two ends together, without being the same address. Returns the number
/// of matching end digits, 0 if it is not a lookalike.
int lookalikeScore(Uint8List a, Uint8List known) {
  int nib(Uint8List x, int i) => i.isOdd ? x[i >> 1] & 0x0f : x[i >> 1] >> 4;
  var lead = 0, trail = 0;
  while (lead < 40 && nib(a, lead) == nib(known, lead)) {
    lead++;
  }
  if (lead == 40) return 0;
  while (trail < 40 && nib(a, 39 - trail) == nib(known, 39 - trail)) {
    trail++;
  }
  final like = (lead >= 3 && trail >= 3) || lead + trail >= 8;
  return like ? lead + trail : 0;
}

/// Short, human-comparable fingerprint of a device identity key.
String identityFingerprint(Uint8List identity) {
  final h = SHA256Digest().process(identity);
  final hex = toHex(h.sublist(0, 8)).toUpperCase();
  return [for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4)].join('-');
}

// ------------------------------------------------------------ wallet record --

class WalletRecordException implements Exception {
  WalletRecordException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// What the phone stores about the wallet. It contains no wallet secret: the
/// private key lives (encrypted) only inside the CheeseKeeper. The salt and
/// iteration count let the phone turn the password into A and U again. The
/// pairing key is this phone's own P-256 key: the device lets only the
/// holder of it open a session.
class WalletRecord {
  WalletRecord({
    required this.address,
    required this.publicKey,
    required this.salt,
    required this.iterations,
    required this.deviceId,
    required this.deviceIdentity,
    required this.pairingKey,
    this.deviceName,
    this.hasMnemonic = true,
    this.share,
    this.shareAlias,
    this.account,
    this.seedOnDevice = false,
  });

  static const int version = 4;

  final String address; // EIP-55 checksummed
  final Uint8List publicKey; // 65-byte secp256k1 public key
  final Uint8List salt;
  final int iterations;
  final String deviceId; // BLE remote id of the paired CheeseKeeper
  final Uint8List deviceIdentity; // pinned P-256 identity key of that device
  final P256KeyPair pairingKey; // this phone's key, known to the device
  final String? deviceName;
  final bool hasMnemonic; // false when imported from a raw private key

  /// Phone key share (protocol 4): where the phone's secret lives -
  /// 'strongbox' or 'tee' (Android Keystore hardware), 'software' (app
  /// storage) - or null for a wallet set up without one.
  final String? share;
  final String? shareAlias; // name of the share key on this phone

  /// The public account key m/44'/60'/0' for MetaMask (wallets from a
  /// recovery phrase; null for an imported private key or an older setup).
  final AccountKey? account;

  /// The recovery phrase was created on the CheeseKeeper and shown only on
  /// its screen: no phone ever saw it (firmware 4.2+).
  final bool seedOnDevice;

  String get deviceFingerprint => identityFingerprint(deviceIdentity);

  WalletRecord copyWith({String? deviceId, String? deviceName, AccountKey? account}) => WalletRecord(
        address: address,
        publicKey: publicKey,
        salt: salt,
        iterations: iterations,
        deviceId: deviceId ?? this.deviceId,
        deviceIdentity: deviceIdentity,
        pairingKey: pairingKey,
        deviceName: deviceName ?? this.deviceName,
        hasMnemonic: hasMnemonic,
        share: share,
        shareAlias: shareAlias,
        account: account ?? this.account,
        seedOnDevice: seedOnDevice,
      );

  Map<String, dynamic> toJson() => {
        'v': version,
        'address': address,
        'pub': toHex(publicKey),
        'kdf': 'pbkdf2-hmac-sha256',
        'iter': iterations,
        'salt': base64Encode(salt),
        'deviceId': deviceId,
        'deviceKey': toHex(deviceIdentity),
        'pairing': toHex(pairingKey.privateKey),
        if (deviceName != null) 'deviceName': deviceName,
        'mnemonic': hasMnemonic,
        if (share != null) 'share': share,
        if (shareAlias != null) 'shareAlias': shareAlias,
        if (account != null) 'account': account!.toJson(),
        if (seedOnDevice) 'seedOnDevice': true,
      };

  factory WalletRecord.fromJson(Map<String, dynamic> json) {
    // Version 3 records (no phone share) still work with firmware 4.
    if (json['v'] != version && json['v'] != 3) {
      throw WalletRecordException(
          'This wallet was set up with an older CheeseKeeper version. Flash firmware 4.x, '
          'then set the wallet up again and restore it from your recovery phrase.');
    }
    return WalletRecord(
      address: json['address'] as String,
      publicKey: fromHex(json['pub'] as String),
      iterations: json['iter'] as int,
      salt: base64Decode(json['salt'] as String),
      deviceId: json['deviceId'] as String,
      deviceIdentity: fromHex(json['deviceKey'] as String),
      pairingKey: P256KeyPair.fromPrivate(fromHex(json['pairing'] as String)),
      deviceName: json['deviceName'] as String?,
      hasMnemonic: json['mnemonic'] as bool? ?? true,
      share: json['share'] as String?,
      shareAlias: json['shareAlias'] as String?,
      account: json['account'] == null ? null : AccountKey.fromJson(json['account'] as Map<String, dynamic>),
      seedOnDevice: json['seedOnDevice'] as bool? ?? false,
    );
  }
}
