import 'package:flutter/foundation.dart';

import '../crypto/ck_crypto.dart';
import '../services/transaction_service.dart';
import '../services/wallet_service.dart';

/// App-wide wallet state: which wallet is on this phone and whether the user
/// has logged in. No secret is kept here - only the public vault.
class WalletSession extends ChangeNotifier {
  WalletVault? _vault;
  bool _loaded = false;
  bool _unlocked = false;
  String? _loadError;

  bool get loaded => _loaded;
  bool get hasWallet => _vault != null;
  bool get loggedIn => _unlocked && _vault != null;
  WalletVault? get vault => _vault;
  String? get address => _vault?.address;
  String? get loadError => _loadError;

  Future<void> load() async {
    try {
      _vault = await WalletService.loadVault();
    } catch (e) {
      _loadError = 'Stored wallet is unreadable: $e';
      _vault = null;
    }
    _loaded = true;
    notifyListeners();
  }

  void setWallet(WalletVault vault) {
    _vault = vault;
    _unlocked = true;
    notifyListeners();
  }

  void markLoggedIn() {
    _unlocked = true;
    notifyListeners();
  }

  void lock() {
    _unlocked = false;
    notifyListeners();
  }

  /// Removes the wallet from this phone (the device is wiped separately).
  Future<void> forgetWallet() async {
    await WalletService.deleteVault();
    await TransactionService.clear();
    _vault = null;
    _unlocked = false;
    notifyListeners();
  }
}
