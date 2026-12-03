// The wallet's lifecycle on top of the crypto and device protocol layers:
// create/restore (pair a device), log in, unlock secrets for signing.
import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import '../crypto/ck_crypto.dart';
import '../device/ck_protocol.dart';
import '../wallet/hd_wallet.dart';

class WalletService {
  WalletService._();

  static const _vaultKey = 'ck_vault_v1';

  static Future<WalletVault?> loadVault() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_vaultKey);
    if (raw == null) return null;
    return WalletVault.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  static Future<void> saveVault(WalletVault vault) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_vaultKey, jsonEncode(vault.toJson()));
  }

  static Future<void> deleteVault() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_vaultKey);
  }

  /// Pairs an empty CheeseKeeper with a new or restored wallet and stores
  /// the sealed vault on the phone.
  static Future<WalletVault> createWallet({
    required CkClient client,
    required String password,
    required WalletSecrets secrets,
    required String deviceId,
    String? deviceName,
    int iterations = defaultKdfIterations,
    void Function(String step)? onProgress,
    void Function(int timeoutMs)? onButton,
  }) async {
    final address = HdWallet.addressOf(secrets.privateKey);
    onProgress?.call('Deriving keys from your password…');
    final salt = randomBytes(16);
    final keys = await PasswordKeys.derive(password, salt, iterations);
    try {
      onProgress?.call('Pairing with your CheeseKeeper…');
      final deviceSecret = await client.provision(keys.authKey, onButton: onButton);
      onProgress?.call('Encrypting your wallet…');
      final vault = WalletVault.seal(
        secrets: secrets,
        address: address,
        keys: keys,
        deviceSecret: deviceSecret,
        salt: salt,
        iterations: iterations,
        deviceId: deviceId,
        deviceName: deviceName,
      );
      // Prove the sealed vault opens and the device accepts the password.
      onProgress?.call('Verifying…');
      final check = vault.open(keys, deviceSecret);
      final ok = HdWallet.addressOf(check.privateKey) == address;
      check.dispose();
      wipe(deviceSecret);
      if (!ok) throw VaultException('Internal error: vault verification failed.');
      await client.verify(keys.authKey);
      await saveVault(vault);
      return vault;
    } finally {
      keys.dispose();
    }
  }

  /// Login: the device checks the password (no secret leaves the device).
  static Future<void> login({
    required CkClient client,
    required WalletVault vault,
    required String password,
  }) async {
    final keys = await PasswordKeys.derive(password, vault.salt, vault.iterations);
    try {
      await client.verify(keys.authKey);
    } finally {
      keys.dispose();
    }
  }

  /// Unlocks the wallet secrets (needs password + device + button press).
  /// The caller must call [WalletSecrets.dispose] as soon as it is done.
  static Future<WalletSecrets> unlock({
    required CkClient client,
    required WalletVault vault,
    required String password,
    void Function(int timeoutMs)? onButton,
  }) async {
    final keys = await PasswordKeys.derive(password, vault.salt, vault.iterations);
    Uint8List? deviceSecret;
    try {
      deviceSecret = await client.unlock(keys.authKey, onButton: onButton);
      final secrets = vault.open(keys, deviceSecret);
      if (HdWallet.addressOf(secrets.privateKey) != vault.address) {
        secrets.dispose();
        throw VaultException('Decrypted key does not match the wallet address.');
      }
      return secrets;
    } finally {
      keys.dispose();
      wipe(deviceSecret);
    }
  }

  /// Erases the device (password + button) and the local vault.
  static Future<void> wipeEverything({
    required CkClient client,
    required WalletVault vault,
    required String password,
    void Function(int timeoutMs)? onButton,
  }) async {
    final keys = await PasswordKeys.derive(password, vault.salt, vault.iterations);
    try {
      await client.wipe(keys.authKey, onButton: onButton);
    } finally {
      keys.dispose();
    }
    await deleteVault();
  }
}
