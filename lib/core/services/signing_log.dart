// The phone's copy of the device's signing log (protocol 4).
//
// The CheeseKeeper appends every signature it makes to a hash chain,
//   head(n) = keccak256("ck-log-v4" || head(n-1) || n || signed hash),
// before it releases the signature, and reports the count and head. The
// phone keeps its own copy and advances it only for signatures it asked
// for. If the device's log ever moves without this phone (the device was
// made to sign something while out of your sight) or no longer matches
// (it was reset or replaced), the app says so.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../crypto/ck_crypto.dart';
import '../device/ck_protocol.dart';

enum LogCheckKind { ok, unknownSignatures, mismatch }

class SigningLogCheck {
  const SigningLogCheck(this.kind, {this.device, this.mine});
  final LogCheckKind kind;

  /// What the device reports.
  final SigningLogState? device;

  /// What this phone expected.
  final SigningLogState? mine;

  bool get ok => kind == LogCheckKind.ok;

  /// Signatures the device made that this phone did not ask for.
  int get extra => (device?.count ?? 0) - (mine?.count ?? 0);

  String get message => switch (kind) {
        LogCheckKind.ok => 'The device\'s signing log matches this phone.',
        LogCheckKind.unknownSignatures =>
          'Your CheeseKeeper made $extra signature${extra == 1 ? '' : 's'} that this phone did '
              'not ask for. Someone may have used the device with your password. Move your funds '
              'to a new wallet unless you know why.',
        LogCheckKind.mismatch => 'Your CheeseKeeper\'s signing log does not match this phone\'s '
            'copy (device: ${device?.count ?? '?'} signatures, log ${device?.short ?? '?'}; phone: '
            '${mine?.count ?? '?'}, log ${mine?.short ?? '?'}). The device may have been reset or '
            'replaced.',
      };
}

class SigningLog {
  SigningLog._();

  /// The latest problem found (null: none). The dashboard shows it.
  static final ValueNotifier<SigningLogCheck?> alert = ValueNotifier(null);

  static String _key(String address) => 'ck_log_v4_${address.toLowerCase()}';

  static Future<(SigningLogState?, Uint8List?)> _load(String address) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(address));
    if (raw == null) return (null, null);
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final pend = j['pend'] as String?;
      return (SigningLogState.fromJson(j), pend == null ? null : fromHex(pend));
    } catch (_) {
      return (null, null);
    }
  }

  static Future<void> _save(String address, SigningLogState s, [Uint8List? pending]) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key(address), jsonEncode({...s.toJson(), if (pending != null) 'pend': toHex(pending)}));
  }

  /// The log of a freshly provisioned device: empty, starting from the key.
  static Future<void> start(String address, Uint8List walletPublicKey) {
    alert.value = null;
    return _save(address, SigningLogState(0, logGenesis(walletPublicKey)));
  }

  /// Our own phone's copy, or null if none was kept yet.
  static Future<SigningLogState?> mine(String address) async => (await _load(address)).$1;

  /// Remembers which hash we are about to have signed, so that a signature
  /// whose reply was lost (link dropped) is recognised as ours later.
  static Future<void> beforeSign(String address, Uint8List hash) async {
    final (mine, _) = await _load(address);
    if (mine != null) await _save(address, mine, hash);
  }

  /// Checks the log the device returned with our signature over [hash].
  static Future<SigningLogCheck> afterSign(
      String address, Uint8List hash, SigningLogState? device) async {
    if (device == null) return const SigningLogCheck(LogCheckKind.ok); // firmware 3
    final (mine, _) = await _load(address);
    if (mine == null || device.sameAs(mine)) {
      await _save(address, device); // first use, or already adopted by check()
      return const SigningLogCheck(LogCheckKind.ok);
    }
    final next = SigningLogState(mine.count + 1, logNext(mine.head, mine.count + 1, hash));
    if (device.sameAs(next)) {
      await _save(address, device);
      return const SigningLogCheck(LogCheckKind.ok);
    }
    return _report(SigningLogCheck(
        device.count > next.count ? LogCheckKind.unknownSignatures : LogCheckKind.mismatch,
        device: device,
        mine: mine));
  }

  /// Compares the device's log (from `info`) with this phone's copy.
  static Future<SigningLogCheck> check(String address, DeviceInfo info) async {
    final device = info.log;
    if (device == null) return const SigningLogCheck(LogCheckKind.ok);
    final (mine, pending) = await _load(address);
    if (mine == null) {
      // A wallet set up before the phone kept a log: trust on first use.
      await _save(address, device);
      return const SigningLogCheck(LogCheckKind.ok);
    }
    if (device.sameAs(mine)) return const SigningLogCheck(LogCheckKind.ok);
    if (pending != null &&
        device.sameAs(SigningLogState(mine.count + 1, logNext(mine.head, mine.count + 1, pending)))) {
      await _save(address, device); // our own request; its reply was lost
      return const SigningLogCheck(LogCheckKind.ok);
    }
    return _report(SigningLogCheck(
        device.count > mine.count ? LogCheckKind.unknownSignatures : LogCheckKind.mismatch,
        device: device,
        mine: mine));
  }

  static SigningLogCheck _report(SigningLogCheck c) {
    alert.value = c;
    return c;
  }

  /// The user looked into an alert and accepts the device's log as it is.
  static Future<void> accept(String address, SigningLogState device) async {
    await _save(address, device);
    alert.value = null;
  }

  static Future<void> forget(String address) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(address));
    alert.value = null;
  }
}
