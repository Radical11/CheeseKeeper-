// The tokens shown for each network: the built-in list plus tokens the user
// added by contract address.
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../chain/erc20.dart';

class TokenService {
  TokenService._();

  static String _key(int chainId) => 'ck_tokens_$chainId';

  static Future<List<TokenInfo>> tokens(int chainId) async {
    final prefs = await SharedPreferences.getInstance();
    final hidden = prefs.getStringList('${_key(chainId)}_hidden') ?? const [];
    final custom = <TokenInfo>[];
    final raw = prefs.getString(_key(chainId));
    if (raw != null) {
      for (final e in jsonDecode(raw) as List<dynamic>) {
        custom.add(TokenInfo.fromJson(e as Map<String, dynamic>));
      }
    }
    return [
      for (final t in Erc20.builtIn[chainId] ?? const <TokenInfo>[])
        if (!hidden.contains(t.address.toLowerCase())) t,
      ...custom,
    ];
  }

  static Future<void> add(int chainId, TokenInfo token) async {
    final prefs = await SharedPreferences.getInstance();
    final hiddenKey = '${_key(chainId)}_hidden';
    final hidden = prefs.getStringList(hiddenKey) ?? <String>[];
    if (hidden.remove(token.address.toLowerCase())) await prefs.setStringList(hiddenKey, hidden);
    final all = await tokens(chainId);
    if (all.any((t) => t.address.toLowerCase() == token.address.toLowerCase())) return;
    final custom = all.where((t) => !t.builtIn).toList()..add(token);
    await prefs.setString(_key(chainId), jsonEncode([for (final t in custom) t.toJson()]));
  }

  static Future<void> remove(int chainId, TokenInfo token) async {
    final prefs = await SharedPreferences.getInstance();
    if (token.builtIn) {
      final hiddenKey = '${_key(chainId)}_hidden';
      final hidden = prefs.getStringList(hiddenKey) ?? <String>[];
      hidden.add(token.address.toLowerCase());
      await prefs.setStringList(hiddenKey, hidden);
      return;
    }
    final custom = (await tokens(chainId))
        .where((t) => !t.builtIn && t.address.toLowerCase() != token.address.toLowerCase())
        .toList();
    await prefs.setString(_key(chainId), jsonEncode([for (final t in custom) t.toJson()]));
  }
}
