import 'package:web3dart/web3dart.dart';

class Validators {
  Validators._();

  /// Returns why a new password is too weak, or null if it is acceptable.
  static String? passwordProblem(String value) {
    if (value.length < 8) return 'Use at least 8 characters.';
    if (!value.contains(RegExp(r'[A-Za-z]')) || !value.contains(RegExp(r'\d'))) {
      return 'Use both letters and numbers.';
    }
    return null;
  }

  /// Validates a 0x address, including the EIP-55 checksum when mixed-case.
  static String? addressProblem(String value) {
    final v = value.trim();
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(v)) {
      return 'An address is 0x followed by 40 hex characters.';
    }
    final hasLower = v.substring(2).contains(RegExp('[a-f]'));
    final hasUpper = v.substring(2).contains(RegExp('[A-F]'));
    if (hasLower && hasUpper) {
      try {
        EthereumAddress.fromHex(v, enforceEip55: true);
      } catch (_) {
        return 'Address checksum is wrong - check for a typo.';
      }
    }
    return null;
  }
}
