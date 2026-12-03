import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/transaction.dart';
import 'chain_service.dart';

/// Local history of transactions sent from this phone.
class TransactionService {
  TransactionService._();

  static const _key = 'tx_history_v2';

  static Future<List<WalletTransaction>> list() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    final arr = json.decode(raw) as List<dynamic>;
    return arr.map((e) => WalletTransaction.fromMap(e as Map<String, dynamic>)).toList();
  }

  static Future<void> add(WalletTransaction tx) async {
    final all = await list();
    all.insert(0, tx);
    await _save(all);
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }

  static Future<void> _save(List<WalletTransaction> txs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, json.encode(txs.map((e) => e.toMap()).toList()));
  }

  /// Updates pending transactions from their on-chain receipts.
  static Future<List<WalletTransaction>> refreshStatuses() async {
    final all = await list();
    var changed = false;
    for (var i = 0; i < all.length; i++) {
      if (all[i].status != 'Pending') continue;
      try {
        final ok = await ChainService.receiptStatus(all[i].hash);
        if (ok != null) {
          all[i] = all[i].copyWith(status: ok ? 'Success' : 'Failed');
          changed = true;
        }
      } on ChainException {
        break; // node unreachable; keep what we have
      }
    }
    if (changed) await _save(all);
    return all;
  }
}
