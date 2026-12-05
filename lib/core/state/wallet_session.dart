import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../crypto/ck_crypto.dart';
import '../services/transaction_service.dart';
import '../services/wallet_service.dart';

/// App-wide wallet state: which wallet is on this phone and whether the UI
/// is unlocked. No secret is kept here: the record is public data, and every
/// payment asks for the password again anyway.
///
/// The UI locks itself after [autoLock] without interaction, and when the
/// app returns from the background after more than a minute.
class WalletSession extends ChangeNotifier {
  static const _autoLockKey = 'ck_autolock_minutes';
  static const autoLockChoices = [1, 5, 15, 60];
  static const backgroundGrace = Duration(minutes: 1);

  WalletRecord? _record;
  bool _loaded = false;
  bool _unlocked = false;
  String? _loadError;
  Duration _autoLock = const Duration(minutes: 5);
  Timer? _idleTimer;
  DateTime? _backgroundedAt;

  bool get loaded => _loaded;
  bool get hasWallet => _record != null;
  bool get loggedIn => _unlocked && _record != null;
  WalletRecord? get record => _record;
  String? get address => _record?.address;
  String? get loadError => _loadError;
  Duration get autoLock => _autoLock;

  Future<void> load() async {
    try {
      _record = await WalletService.loadRecord();
    } catch (e) {
      _loadError = e is WalletRecordException ? e.message : 'Stored wallet is unreadable: $e';
      _record = null;
    }
    final prefs = await SharedPreferences.getInstance();
    _autoLock = Duration(minutes: prefs.getInt(_autoLockKey) ?? 5);
    _loaded = true;
    notifyListeners();
  }

  void setWallet(WalletRecord record) {
    _record = record;
    _loadError = null;
    _unlocked = true;
    _restartIdleTimer();
    notifyListeners();
  }

  void markLoggedIn() {
    _unlocked = true;
    _restartIdleTimer();
    notifyListeners();
  }

  void lock() {
    _idleTimer?.cancel();
    if (!_unlocked) return;
    _unlocked = false;
    notifyListeners();
  }

  Future<void> setAutoLock(Duration d) async {
    _autoLock = d;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_autoLockKey, d.inMinutes);
    _restartIdleTimer();
    notifyListeners();
  }

  /// Called on every touch while unlocked.
  void touch() {
    if (_unlocked) _restartIdleTimer();
  }

  void onBackground() => _backgroundedAt = DateTime.now();

  void onForeground() {
    final since = _backgroundedAt;
    _backgroundedAt = null;
    if (since != null && DateTime.now().difference(since) > backgroundGrace) lock();
  }

  void _restartIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_autoLock, lock);
  }

  /// Removes the wallet from this phone (the device is wiped separately).
  Future<void> forgetWallet() async {
    final record = _record;
    if (record != null) {
      await WalletService.forgetLocal(record);
    } else {
      await WalletService.deleteRecord();
    }
    await TransactionService.clear();
    _idleTimer?.cancel();
    _record = null;
    _loadError = null;
    _unlocked = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _idleTimer?.cancel();
    super.dispose();
  }
}
