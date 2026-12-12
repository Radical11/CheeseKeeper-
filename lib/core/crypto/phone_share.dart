// The phone's key share (the "pocket blind oracle").
//
// With a share, the password keys A and U are no longer a function of the
// password alone: the app mixes in HMAC(K, input), where K is a secret key
// that never leaves this phone's secure hardware (Android Keystore, in the
// StrongBox chip when the phone has one, otherwise the TEE). So:
//   * someone who steals the device and learns the password still cannot
//     make it sign: they also need this phone, unlocked;
//   * someone who copies the app's data cannot guess passwords offline
//     against anything it holds: K cannot be exported.
// Losing the phone does not lose the funds: the recovery phrase restores
// the wallet onto a new phone and device (the share is not part of it).
//
// Where no secure hardware is reachable (web, desktop, tests) the share is a
// random key kept with the app's data ("software"): it still binds the
// wallet to this installation, without the hardware guarantee.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ck_crypto.dart';

class PhoneShareException implements Exception {
  PhoneShareException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A share key on this phone: [kind] is what the device is told
/// ('hardware' / 'software'), [ref] where the key lives ("keystore:<alias>"
/// or "prefs:<alias>").
class PhoneShare {
  PhoneShare._(this.kind, this.ref);

  static const _channel = MethodChannel('io.cheesekeeper/keystore');
  static const _prefsPrefix = 'ck_share_';

  /// Use the software share even where the Keystore exists (tests).
  @visibleForTesting
  static bool forceSoftware = false;

  final String kind;
  final String ref;

  String get _backend => ref.substring(0, ref.indexOf(':'));
  String get _alias => ref.substring(ref.indexOf(':') + 1);

  /// 'StrongBox', 'TEE' or 'software', for the settings page.
  Future<String> describe() async {
    if (_backend != 'keystore') return 'software';
    try {
      final level = await _channel.invokeMethod<String>('level', {'alias': _alias});
      return switch (level) { 'strongbox' => 'StrongBox', 'tee' => 'TEE', _ => 'software' };
    } on PlatformException {
      return 'missing';
    } on MissingPluginException {
      return 'missing';
    }
  }

  static bool get _keystorePossible =>
      !forceSoftware && !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Creates a new share key for a wallet being set up.
  static Future<PhoneShare> create() async {
    final alias = 'ck_share_${toHex(randomBytes(8))}';
    if (_keystorePossible) {
      try {
        final level = await _channel.invokeMethod<String>('ensure', {'alias': alias});
        if (level != null) {
          return PhoneShare._(
              level == 'strongbox' || level == 'tee' ? 'hardware' : 'software', 'keystore:$alias');
        }
      } catch (e) {
        // No keystore here (old Android, no plugin, tests): software share.
        debugPrint('Keystore share unavailable ($e): using a software share');
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefsPrefix$alias', toHex(randomBytes(32)));
    return PhoneShare._('software', 'prefs:$alias');
  }

  /// The share of an existing wallet ([WalletRecord.share] / shareAlias).
  static PhoneShare? of(WalletRecord record) {
    final kind = record.share;
    final ref = record.shareAlias;
    if (kind == null || kind == 'none' || ref == null || !ref.contains(':')) return null;
    return PhoneShare._(kind, ref);
  }

  /// HMAC-SHA256 of [input] under the share key. Never falls back to another
  /// key: a wrong share would only produce wrong-password attempts.
  Future<Uint8List> mac(Uint8List input) async {
    if (_backend == 'keystore') {
      try {
        final out = await _channel.invokeMethod<Uint8List>('mac', {'alias': _alias, 'data': input});
        if (out == null || out.length != 32) throw PhoneShareException(_missing);
        // Platform-channel bytes are a read-only view of the message buffer;
        // hand back a copy the caller can wipe.
        return Uint8List.fromList(out);
      } on PlatformException catch (e) {
        if (e.code == 'locked') {
          throw PhoneShareException('Unlock your phone first: its key share only works while '
              'the phone is unlocked.');
        }
        throw PhoneShareException(_missing);
      } on MissingPluginException {
        throw PhoneShareException(_missing);
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final hex = prefs.getString('$_prefsPrefix$_alias');
    if (hex == null) throw PhoneShareException(_missing);
    final key = fromHex(hex);
    try {
      return hmacSha256(key, input);
    } finally {
      wipe(key);
    }
  }

  /// Destroys the share key (the wallet record is going away).
  Future<void> delete() async {
    try {
      if (_backend == 'keystore') {
        await _channel.invokeMethod<void>('delete', {'alias': _alias});
      } else {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('$_prefsPrefix$_alias');
      }
    } catch (_) {
      // best effort: an orphaned key opens nothing on its own
    }
  }

  static const _missing = 'This phone\'s key share for the wallet is missing (the app was '
      'reinstalled, or the phone\'s keystore was reset). Without it the password alone cannot '
      'unlock the CheeseKeeper. Factory-reset the device (hold BOOT for 10 s) and set the '
      'wallet up again from your recovery phrase.';
}
