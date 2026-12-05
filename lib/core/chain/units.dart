// Exact decimal <-> integer conversion for token amounts (no floating point).
class Units {
  Units._();

  static BigInt _pow10(int n) => BigInt.from(10).pow(n);

  /// Parses "1.25" into the smallest unit of a token with [decimals].
  static BigInt parse(String input, int decimals) {
    final s = input.trim().replaceAll(',', '');
    final ok = decimals == 0
        ? RegExp(r'^\d+$').hasMatch(s)
        : RegExp('^(\\d+(\\.\\d{0,$decimals})?|\\.\\d{1,$decimals})\$').hasMatch(s);
    if (!ok) {
      throw FormatException(decimals == 0
          ? 'Enter a whole number.'
          : 'Enter an amount like 0.5 (at most $decimals decimals).');
    }
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? BigInt.zero : BigInt.parse(parts[0]);
    final frac = parts.length > 1 && parts[1].isNotEmpty
        ? BigInt.parse(parts[1].padRight(decimals, '0'))
        : BigInt.zero;
    return whole * _pow10(decimals) + frac;
  }

  /// Formats [value] with at most [maxFraction] fractional digits
  /// (truncated, trailing zeros dropped). Digits beyond [maxFraction] are
  /// shown as "<0.000001" style only when the result would otherwise be 0.
  static String format(BigInt value, int decimals, {int maxFraction = 6}) {
    final negative = value.isNegative;
    final v = value.abs();
    final unit = _pow10(decimals);
    final whole = v ~/ unit;
    final digits = maxFraction < decimals ? maxFraction : decimals;
    var frac = decimals == 0 ? '' : (v % unit).toString().padLeft(decimals, '0').substring(0, digits);
    frac = frac.replaceFirst(RegExp(r'0+$'), '');
    if (whole == BigInt.zero && frac.isEmpty && v > BigInt.zero && digits > 0) {
      return '${negative ? '-' : ''}<0.${'0' * (digits - 1)}1';
    }
    final wholeStr = _group(whole.toString());
    return '${negative ? '-' : ''}$wholeStr${frac.isEmpty ? '' : '.$frac'}';
  }

  /// Full precision, no grouping: suitable for putting back in an input.
  static String plain(BigInt value, int decimals) {
    final unit = _pow10(decimals);
    final whole = value ~/ unit;
    if (decimals == 0) return whole.toString();
    final frac = (value % unit).toString().padLeft(decimals, '0').replaceFirst(RegExp(r'0+$'), '');
    return frac.isEmpty ? whole.toString() : '$whole.$frac';
  }

  static String _group(String digits) {
    final b = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) b.write(',');
      b.write(digits[i]);
    }
    return b.toString();
  }

  static final BigInt gwei = _pow10(9);

  static String formatGwei(BigInt wei) {
    if (wei < gwei ~/ BigInt.from(100) && wei > BigInt.zero) return '<0.01';
    return format(wei, 9, maxFraction: 2);
  }
}
