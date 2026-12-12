// The wallet's lifecycle on top of the crypto and device protocol layers:
// create/restore (pair a device), log in, sign, erase.
//
// The phone never stores the private key. During setup it exists in memory
// just long enough to hand it to the CheeseKeeper (inside the encrypted
// session); afterwards every signature is made by the device.
//
// Protocol 4: the password keys also include this phone's key share (see
// phone_share.dart), and the phone keeps its own copy of the device's
// signing log (signing_log.dart).
import 'dart:convert';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/crypto.dart' show keccak256;

import '../crypto/ck_crypto.dart';
import '../crypto/phone_share.dart';
import '../device/ck_protocol.dart';
import '../qr/eth_qr.dart';
import '../wallet/hd_wallet.dart';
import 'signing_log.dart';

class WalletService {
  WalletService._();

  static const _recordKey = 'ck_wallet_v3'; // holds v3 and v4 records
  static const _legacyKeys = ['ck_vault_v1', 'ck_wallet_v2'];

  /// The password keys of an existing wallet (with its phone share, if any).
  static Future<PasswordKeys> _keys(WalletRecord record, String password) {
    final share = PhoneShare.of(record);
    return PasswordKeys.derive(password, record.salt, record.iterations, share: share?.mac);
  }

  static Future<WalletRecord?> loadRecord() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_recordKey);
    if (raw == null) {
      for (final k in _legacyKeys) {
        if (prefs.containsKey(k)) {
          throw WalletRecordException(
              'This wallet was set up with an older CheeseKeeper version. Since version 3 the '
              'device is paired with this phone and reads every transaction itself. Flash '
              'firmware 4.x, then set up again and restore from your recovery phrase.');
        }
      }
      return null;
    }
    return WalletRecord.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  /// A password proof right after setup. The wallet is already saved on
  /// both sides by then; a lost link here is not an error (logging in runs
  /// the same proof), but a device that refuses the password it was just
  /// given is.
  static Future<void> _checkStored(CkClient client, Uint8List authKey) async {
    try {
      await client.verify(authKey);
    } on CkDeviceException catch (e) {
      if (e.code != 'timeout' && e.code != 'disconnected') rethrow;
    }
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
    AccountKey? account,
    int iterations = defaultKdfIterations,
    void Function(String step)? onProgress,
    void Function(int timeoutMs)? onButton,
  }) async {
    final hello = client.helloInfo;
    if (hello == null || !client.hasSession) throw CkDeviceException('need_session');
    final publicKey = ethPublicKey(privateKey);
    final address = HdWallet.addressOf(privateKey);
    // The account key must lead to this very key, or MetaMask would show a
    // different address than the one the device signs for.
    if (account != null && !accountMatches(account, publicKey)) {
      wipe(privateKey);
      throw StateError('The account key does not match the wallet key.');
    }
    onProgress?.call('Creating this phone\'s key share…');
    // A secret in this phone's secure hardware, mixed into the password
    // keys: the device then needs this phone as well as the password.
    final share = await PhoneShare.create();
    onProgress?.call('Deriving keys from your password…');
    final salt = randomBytes(16);
    final PasswordKeys keys;
    try {
      keys = await PasswordKeys.derive(password, salt, iterations, share: share.mac);
    } catch (_) {
      await share.delete();
      wipe(privateKey);
      rethrow;
    }
    // This phone's pairing key: from now on the device talks only to it.
    final pairing = p256Generate();
    var done = false;
    try {
      onProgress?.call('Moving your key into the CheeseKeeper…');
      final devicePub = await client.provision(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        privateKey: privateKey,
        publicKey: publicKey,
        phonePairingKey: pairing.publicKey,
        share: share.kind,
        onButton: onButton,
      );
      wipe(privateKey);
      if (!constantTimeEquals(devicePub, publicKey)) {
        throw CkDeviceException('crypto_error');
      }
      // The device holds the wallet now: keep this phone's half before
      // anything else can fail, or a dropped link here would leave a device
      // that no phone can open.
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
        share: share.kind,
        shareAlias: share.ref,
        account: account,
      );
      await saveRecord(record);
      await SigningLog.start(address, publicKey);
      done = true;
      onProgress?.call('Verifying…');
      await _checkStored(client, keys.authKey);
      return record;
    } finally {
      wipe(privateKey);
      keys.dispose();
      if (!done) await share.delete();
    }
  }

  /// Starts a wallet that the CheeseKeeper creates itself (firmware 4.2+
  /// with a screen): the recovery phrase is made by the device and shown
  /// only on its screen. Continue with [DeviceSeedSetup.answer] for each
  /// backup question and [DeviceSeedSetup.finish].
  static Future<DeviceSeedSetup> startDeviceWallet({
    required CkClient client,
    required String password,
    int iterations = defaultKdfIterations,
    void Function(String step)? onProgress,
  }) async {
    final hello = client.helloInfo;
    if (hello == null || !client.hasSession) throw CkDeviceException('need_session');
    onProgress?.call("Creating this phone's key share…");
    final share = await PhoneShare.create();
    final salt = randomBytes(16);
    PasswordKeys? keys;
    final pairing = p256Generate();
    try {
      onProgress?.call('Deriving keys from your password…');
      keys = await PasswordKeys.derive(password, salt, iterations, share: share.mac);
      onProgress?.call('Your CheeseKeeper is making your recovery phrase…');
      final start = await client.generate(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        phonePairingKey: pairing.publicKey,
        share: share.kind,
        // Mixed in by the device; it cannot make the phrase predictable.
        entropy: randomBytes(32),
      );
      return DeviceSeedSetup._(client, keys, share, pairing, salt, iterations, start, hello.identity);
    } catch (_) {
      keys?.dispose();
      pairing.dispose();
      await share.delete();
      rethrow;
    }
  }

  /// Login: the device checks the password (nothing is released).
  static Future<void> login({
    required CkClient client,
    required WalletRecord record,
    required String password,
  }) async {
    final keys = await _keys(record, password);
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
    final keys = await _keys(record, password);
    final hash = keccak256(transaction);
    try {
      await SigningLog.beforeSign(record.address, hash);
      final signed = await client.sign(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        transaction: transaction,
        onButton: onButton,
      );
      // The payment goes ahead either way (it is the one the user asked
      // for); a log problem is about other signatures and is shown apart.
      await SigningLog.afterSign(record.address, hash, signed.log);
      return signed;
    } finally {
      keys.dispose();
    }
  }

  /// Sets the device's cooling-off delay for first payments to new payees
  /// (minutes, 0 = off; password + button). Turning it down or off first
  /// waits out the current delay (`cooling_off`: ask again later).
  static Future<int> setCoolingOff({
    required CkClient client,
    required WalletRecord record,
    required String password,
    required int minutes,
    void Function(int timeoutMs)? onButton,
  }) async {
    final keys = await _keys(record, password);
    try {
      return await client.setPolicy(keys.authKey, minutes, onButton: onButton);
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
    final keys = await _keys(record, password);
    try {
      await client.wipe(keys.authKey, onButton: onButton);
    } finally {
      keys.dispose();
    }
    await forgetLocal(record);
  }

  /// Removes everything this phone keeps for the wallet: the record, the
  /// key share and the signing log copy.
  static Future<void> forgetLocal(WalletRecord record) async {
    await PhoneShare.of(record)?.delete();
    await SigningLog.forget(record.address);
    await deleteRecord();
  }

  /// True if account 1 of [account] (m/44'/60'/0'/0/0) is [publicKey].
  static bool accountMatches(AccountKey account, Uint8List publicKey) =>
      constantTimeEquals(HdWallet.publicKeyFromAccount(account), HdWallet.compress(publicKey));

  /// Adds the MetaMask account key to a wallet set up without it, from its
  /// recovery phrase (which must lead to this wallet's address).
  static Future<WalletRecord> addAccountKey(WalletRecord record, String phrase) async {
    if (!phraseMatches(record, phrase)) {
      throw StateError('That recovery phrase does not lead to this wallet.');
    }
    final account = HdWallet.accountKeyFromMnemonic(phrase);
    if (!accountMatches(account, record.publicKey)) {
      throw StateError('The account key does not match the wallet key.');
    }
    final updated = record.copyWith(account: account);
    await saveRecord(updated);
    return updated;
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

/// A wallet the CheeseKeeper is creating (see [WalletService.startDeviceWallet]).
/// The phone holds only the password keys, its share and its pairing key;
/// the recovery phrase stays on the device's screen.
class DeviceSeedSetup {
  DeviceSeedSetup._(this._client, this._keys, this._share, this._pairing, this._salt, this._iterations,
      this.start, this._identity);

  final CkClient _client;
  final PasswordKeys _keys;
  final PhoneShare _share;
  final P256KeyPair _pairing;
  final Uint8List _salt;
  final int _iterations;
  final Uint8List _identity;
  final GenerateStart start;

  /// The backup question being asked (1-based).
  int question = 1;

  /// Every question answered right: [finish] may store the wallet.
  bool checked = false;

  /// The device answered `finish`: it stored a wallet, whatever happens next.
  bool stored = false;
  bool _closed = false;

  /// The user picked candidate [pick] (0 = A) on the device's screen.
  /// Returns true when the backup check is complete. Throws `wrong_word`
  /// (the device goes back to the words) or `not_shown`.
  Future<bool> answer(int pick) async {
    final bool done;
    try {
      done = await _client.confirmWord(question, pick);
    } on CkDeviceException catch (e) {
      if (e.code == 'wrong_word') question = 1; // the quiz starts over
      rethrow;
    }
    if (done) {
      checked = true;
    } else {
      question++;
    }
    return done;
  }

  /// With a touch screen the quiz is answered on the device itself (the
  /// phone then learns nothing about the answers): asks it how far the user
  /// got. True once every question was answered right. Throws `no_setup`
  /// when the device dropped the words (three wrong answers, or it waited
  /// too long).
  Future<bool> syncFromDevice() async {
    final stage = (await _client.info()).setupStage;
    if (stage == null) throw CkDeviceException('no_setup');
    if (stage == 'checked') checked = true;
    return checked;
  }

  /// Stores the wallet on the device (pairing prompt + button press) and
  /// on this phone. On `button_timeout` it can be called again.
  Future<WalletRecord> finish({
    required String deviceId,
    String? deviceName,
    void Function(String step)? onProgress,
    void Function(int timeoutMs)? onButton,
  }) async {
    onProgress?.call('Storing your wallet in the CheeseKeeper…');
    final wallet = await _client.finishGenerate(onButton: onButton);
    stored = true;
    // MetaMask's account key must lead to the very key the device signs with.
    if (wallet.publicKey.length != 65 || !WalletService.accountMatches(wallet.account, wallet.publicKey)) {
      throw CkDeviceException('crypto_error');
    }
    final address = HdWallet.addressOfPublic(wallet.publicKey);
    final record = WalletRecord(
      address: address,
      publicKey: wallet.publicKey,
      salt: _salt,
      iterations: _iterations,
      deviceId: deviceId,
      deviceIdentity: _identity,
      pairingKey: _pairing,
      deviceName: deviceName,
      hasMnemonic: true,
      share: _share.kind,
      shareAlias: _share.ref,
      account: wallet.account,
      seedOnDevice: true,
    );
    // Saved before the check below: the device already holds the wallet.
    await WalletService.saveRecord(record);
    await SigningLog.start(address, wallet.publicKey);
    _closed = true;
    onProgress?.call('Verifying…');
    await WalletService._checkStored(_client, _keys.authKey);
    _keys.dispose();
    return record;
  }

  /// Gives up: the device drops the phrase (nothing was stored).
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    try {
      await _client.cancel();
    } catch (_) {}
    _keys.dispose();
    _pairing.dispose();
    await _share.delete();
  }
}
