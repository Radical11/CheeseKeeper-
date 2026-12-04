// The wallet's lifecycle on top of the crypto and device protocol layers:
// create/restore (pair a device), log in, sign, erase.
//
// The phone never stores the private key. During setup it exists in memory
// just long enough to hand it to the CheeseKeeper (inside the encrypted
// session); afterwards every signature is made by the device.
import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import '../crypto/ck_crypto.dart';
import '../device/ck_protocol.dart';
import '../wallet/hd_wallet.dart';

class WalletService {
  WalletService._();

  static const _recordKey = 'ck_wallet_v3';
  static const _legacyKeys = ['ck_vault_v1', 'ck_wallet_v2'];

  static Future<WalletRecord?> loadRecord() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_recordKey);
    if (raw == null) {
      for (final k in _legacyKeys) {
        if (prefs.containsKey(k)) {
          throw WalletRecordException(
              'This wallet was set up with an older CheeseKeeper version. Version 3 pairs the '
              'device with this phone and has the device read every transaction itself. Flash '
              'firmware 3.x, then set up again and restore from your recovery phrase.');
        }
      }
      return null;
    }
    return WalletRecord.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  static Future<void> saveRecord(WalletRecord record) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_recordKey, jsonEncode(record.toJson()));
  }

  static Future<void> deleteRecord() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_recordKey);
    for (final k in _legacyKeys) {
      await prefs.remove(k);
    }
  }

  /// Pairs an empty CheeseKeeper (already in an encrypted session on
  /// [client]) with a new or restored wallet. [privateKey] is wiped.
  static Future<WalletRecord> createWallet({
    required CkClient client,
    required String password,
    required Uint8List privateKey,
    required bool hasMnemonic,
    required String deviceId,
    String? deviceName,
    int iterations = defaultKdfIterations,
    void Function(String step)? onProgress,
    void Function(int timeoutMs)? onButton,
  }) async {
    final hello = client.helloInfo;
    if (hello == null || !client.hasSession) throw CkDeviceException('need_session');
    final publicKey = ethPublicKey(privateKey);
    final address = HdWallet.addressOf(privateKey);
    onProgress?.call('Deriving keys from your password…');
    final salt = randomBytes(16);
    final keys = await PasswordKeys.derive(password, salt, iterations);
    // This phone's pairing key: from now on the device talks only to it.
    final pairing = p256Generate();
    try {
      onProgress?.call('Moving your key into the CheeseKeeper…');
      final devicePub = await client.provision(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        privateKey: privateKey,
        publicKey: publicKey,
        phonePairingKey: pairing.publicKey,
        onButton: onButton,
      );
      wipe(privateKey);
      if (!constantTimeEquals(devicePub, publicKey)) {
        throw CkDeviceException('crypto_error');
      }
      onProgress?.call('Verifying…');
      await client.verify(keys.authKey);
      final record = WalletRecord(
        address: address,
        publicKey: publicKey,
        salt: salt,
        iterations: iterations,
        deviceId: deviceId,
        deviceIdentity: hello.identity,
        pairingKey: pairing,
        deviceName: deviceName,
        hasMnemonic: hasMnemonic,
      );
      await saveRecord(record);
      return record;
    } finally {
      wipe(privateKey);
      keys.dispose();
    }
  }

  /// Login: the device checks the password (nothing is released).
  static Future<void> login({
    required CkClient client,
    required WalletRecord record,
    required String password,
  }) async {
    final keys = await PasswordKeys.derive(password, record.salt, record.iterations);
    try {
      await client.verify(keys.authKey);
    } finally {
      keys.dispose();
    }
  }

  /// Has the device sign the unsigned [transaction] (needs password +
  /// button press). The device decodes it itself and reports what it signed.
  static Future<DeviceSignature> signTransaction({
    required CkClient client,
    required WalletRecord record,
    required String password,
    required Uint8List transaction,
    void Function(int timeoutMs)? onButton,
  }) async {
    final keys = await PasswordKeys.derive(password, record.salt, record.iterations);
    try {
      return await client.sign(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        transaction: transaction,
        onButton: onButton,
      );
    } finally {
      keys.dispose();
    }
  }

  /// Erases the device (password + button) and forgets the wallet here.
  static Future<void> wipeEverything({
    required CkClient client,
    required WalletRecord record,
    required String password,
    void Function(int timeoutMs)? onButton,
  }) async {
    final keys = await PasswordKeys.derive(password, record.salt, record.iterations);
    try {
      await client.wipe(keys.authKey, onButton: onButton);
    } finally {
      keys.dispose();
    }
    await deleteRecord();
  }

  /// Checks a written-down recovery phrase against this wallet without
  /// touching the device: the phrase must derive the same address.
  static bool phraseMatches(WalletRecord record, String phrase) {
    if (!HdWallet.isValidMnemonic(phrase)) return false;
    final pk = HdWallet.privateKeyFromMnemonic(phrase);
    final ok = HdWallet.addressOf(pk) == record.address;
    wipe(pk);
    return ok;
  }
}
