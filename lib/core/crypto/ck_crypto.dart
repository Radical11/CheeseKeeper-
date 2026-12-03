// Cryptography shared by the app and the CheeseKeeper device.
//
// Key hierarchy (see docs/SECURITY.md):
//
//   password --PBKDF2-HMAC-SHA256(salt, iterations)--> P (32 bytes)
//   A = HMAC(P, "ck-auth-v1")   auth key, stored on the device, proves the password
//   E = HMAC(P, "ck-enc-v1")    encryption key, never leaves the phone
//   S = 32 random bytes          device secret, generated and kept by the ESP32
//   W = HMAC(E, "ck-wrap-v1" || S)  wallet key: needs password AND device
//
// The wallet (private key + recovery phrase) is sealed with AES-256-GCM under W.
// The labels below must match firmware/cheesekeeper/ck_core.cpp.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:pointycastle/export.dart';

const String labelAuth = 'ck-auth-v1';
const String labelEnc = 'ck-enc-v1';
const String labelWrap = 'ck-wrap-v1';
const String labelVerify = 'ck-verify-v1';
const String labelUnlock = 'ck-unlock-v1';
const String labelWipe = 'ck-wipe-v1';
const String labelTransport = 'ck-xport-v1';

/// PBKDF2 iterations for new wallets. Stored with each vault, so it can be
/// raised later without breaking existing wallets.
const int defaultKdfIterations = 210000;

final Random _rng = Random.secure();

Uint8List randomBytes(int length) =>
    Uint8List.fromList(List<int>.generate(length, (_) => _rng.nextInt(256)));

Uint8List hmacSha256(List<int> key, List<int> message) {
  final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(Uint8List.fromList(key)));
  return mac.process(Uint8List.fromList(message));
}

/// HMAC(key, utf8(label) || data) — the construction used for every derived
/// value and proof in the protocol.
Uint8List labelledMac(List<int> key, String label, [List<int> data = const []]) =>
    hmacSha256(key, [...utf8.encode(label), ...data]);

Uint8List xorBytes(List<int> a, List<int> b) {
  if (a.length != b.length) throw ArgumentError('length mismatch');
  return Uint8List.fromList(List<int>.generate(a.length, (i) => a[i] ^ b[i]));
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Overwrites a buffer that held secret material.
void wipe(List<int>? bytes) {
  if (bytes == null) return;
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = 0;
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

/// Keys derived from the user's password.
class PasswordKeys {
  PasswordKeys._(this.authKey, this.encKey);

  /// A: provisioned onto the device; used to answer its challenges.
  final Uint8List authKey;

  /// E: combined with the device secret to form the wallet key.
  final Uint8List encKey;

  static PasswordKeys deriveSync(String password, Uint8List salt, int iterations) {
    final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    final p = kdf.process(Uint8List.fromList(utf8.encode(password)));
    final keys = PasswordKeys._(labelledMac(p, labelAuth), labelledMac(p, labelEnc));
    wipe(p);
    return keys;
  }

  /// Runs PBKDF2 on a background isolate so the UI stays responsive.
  static Future<PasswordKeys> derive(String password, Uint8List salt, int iterations) async {
    final result = await compute(_deriveIsolate, [password, salt, iterations]);
    return PasswordKeys._(result[0], result[1]);
  }

  static List<Uint8List> _deriveIsolate(List<Object> args) {
    final k = deriveSync(args[0] as String, args[1] as Uint8List, args[2] as int);
    return [k.authKey, k.encKey];
  }

  void dispose() {
    wipe(authKey);
    wipe(encKey);
  }
}

/// Proof that we know A, bound to a single device challenge.
Uint8List challengeProof(Uint8List authKey, String label, Uint8List nonce) =>
    labelledMac(authKey, label, nonce);

/// Removes the transport mask the device puts on its secret.
Uint8List unmaskDeviceSecret(Uint8List authKey, Uint8List nonce, Uint8List masked) {
  final mask = labelledMac(authKey, labelTransport, nonce);
  final secret = xorBytes(masked, mask);
  wipe(mask);
  return secret;
}

class VaultException implements Exception {
  VaultException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// What is sealed inside the vault.
class WalletSecrets {
  WalletSecrets({required this.privateKey, this.mnemonic});

  final Uint8List privateKey;
  final String? mnemonic;

  Uint8List _encode() => Uint8List.fromList(utf8.encode(jsonEncode({
        'pk': toHex(privateKey),
        if (mnemonic != null) 'mnemonic': mnemonic,
      })));

  static WalletSecrets _decode(Uint8List bytes) {
    final map = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    return WalletSecrets(
      privateKey: fromHex(map['pk'] as String),
      mnemonic: map['mnemonic'] as String?,
    );
  }

  void dispose() => wipe(privateKey);
}

/// The encrypted wallet stored on the phone. On its own (or with the password
/// alone, or with the device alone) it reveals nothing.
class WalletVault {
  WalletVault({
    required this.address,
    required this.salt,
    required this.iterations,
    required this.iv,
    required this.ciphertext,
    this.deviceId,
    this.deviceName,
    this.version = 1,
  });

  final int version;
  final String address; // EIP-55 checksummed, public
  final Uint8List salt;
  final int iterations;
  final Uint8List iv;
  final Uint8List ciphertext; // AES-256-GCM output incl. 16-byte tag
  final String? deviceId; // BLE remote id of the paired CheeseKeeper
  final String? deviceName;

  static Uint8List _wrapKey(Uint8List encKey, Uint8List deviceSecret) =>
      labelledMac(encKey, labelWrap, deviceSecret);

  static Uint8List _aad(String address) =>
      Uint8List.fromList(utf8.encode('cheesekeeper-vault-v1:${address.toLowerCase()}'));

  static Uint8List _gcm(bool encrypt, Uint8List key, Uint8List iv, Uint8List aad, Uint8List input) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(encrypt, AEADParameters(KeyParameter(key), 128, iv, aad));
    return cipher.process(input);
  }

  static WalletVault seal({
    required WalletSecrets secrets,
    required String address,
    required PasswordKeys keys,
    required Uint8List deviceSecret,
    required Uint8List salt,
    required int iterations,
    String? deviceId,
    String? deviceName,
  }) {
    final w = _wrapKey(keys.encKey, deviceSecret);
    final iv = randomBytes(12);
    final plain = secrets._encode();
    final ct = _gcm(true, w, iv, _aad(address), plain);
    wipe(w);
    wipe(plain);
    return WalletVault(
      address: address,
      salt: salt,
      iterations: iterations,
      iv: iv,
      ciphertext: ct,
      deviceId: deviceId,
      deviceName: deviceName,
    );
  }

  /// Decrypts the wallet. Throws [VaultException] if the password or device
  /// secret is wrong (the GCM tag will not verify).
  WalletSecrets open(PasswordKeys keys, Uint8List deviceSecret) {
    final w = _wrapKey(keys.encKey, deviceSecret);
    try {
      final plain = _gcm(false, w, iv, _aad(address), ciphertext);
      final secrets = WalletSecrets._decode(plain);
      wipe(plain);
      return secrets;
    } on InvalidCipherTextException {
      throw VaultException('Wrong password or wrong CheeseKeeper device.');
    } on ArgumentError {
      throw VaultException('Wrong password or wrong CheeseKeeper device.');
    } finally {
      wipe(w);
    }
  }

  WalletVault copyWith({String? deviceId, String? deviceName}) => WalletVault(
        version: version,
        address: address,
        salt: salt,
        iterations: iterations,
        iv: iv,
        ciphertext: ciphertext,
        deviceId: deviceId ?? this.deviceId,
        deviceName: deviceName ?? this.deviceName,
      );

  Map<String, dynamic> toJson() => {
        'v': version,
        'address': address,
        'kdf': 'pbkdf2-hmac-sha256',
        'iter': iterations,
        'salt': base64Encode(salt),
        'cipher': 'aes-256-gcm',
        'iv': base64Encode(iv),
        'ct': base64Encode(ciphertext),
        if (deviceId != null) 'deviceId': deviceId,
        if (deviceName != null) 'deviceName': deviceName,
      };

  factory WalletVault.fromJson(Map<String, dynamic> json) {
    if (json['v'] != 1) throw VaultException('Unsupported vault version ${json['v']}');
    return WalletVault(
      address: json['address'] as String,
      iterations: json['iter'] as int,
      salt: base64Decode(json['salt'] as String),
      iv: base64Decode(json['iv'] as String),
      ciphertext: base64Decode(json['ct'] as String),
      deviceId: json['deviceId'] as String?,
      deviceName: json['deviceName'] as String?,
    );
  }
}
