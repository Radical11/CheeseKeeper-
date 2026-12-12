// EIP-681 payment requests ("ethereum:0xabc@11155111?value=1e17"), used by
// the Receive QR code and parsed when a QR code is scanned on Send.
import 'erc20.dart';

class PaymentRequest {
  PaymentRequest({required this.to, this.chainId, this.token, this.amount});

  /// Recipient address.
  final String to;
  final int? chainId;

  /// ERC-20 contract when the request is a token transfer.
  final String? token;

  /// In the asset's smallest unit (wei / token units), if given.
  final BigInt? amount;

  static final _addr = RegExp(r'^0x[0-9a-fA-F]{40}$');

  /// Accepts a bare address or an EIP-681 URI. Throws FormatException.
  static PaymentRequest parse(String input) {
    final text = input.trim();
    if (_addr.hasMatch(text)) return PaymentRequest(to: text);
    if (!text.toLowerCase().startsWith('ethereum:')) {
      throw const FormatException('Not an Ethereum address or payment request.');
    }
    var rest = text.substring('ethereum:'.length);
    if (rest.startsWith('pay-')) rest = rest.substring(4);
    final q = rest.indexOf('?');
    final query = q >= 0 ? Uri.splitQueryString(rest.substring(q + 1)) : <String, String>{};
    if (q >= 0) rest = rest.substring(0, q);
    String? fn;
    final slash = rest.indexOf('/');
    if (slash >= 0) {
      fn = rest.substring(slash + 1);
      rest = rest.substring(0, slash);
    }
    int? chainId;
    final at = rest.indexOf('@');
    if (at >= 0) {
      chainId = int.tryParse(rest.substring(at + 1));
      if (chainId == null) throw const FormatException('Bad chain id in payment request.');
      rest = rest.substring(0, at);
    }
    if (!_addr.hasMatch(rest)) throw const FormatException('Bad address in payment request.');
    if (fn == null) {
      final v = query['value'];
      return PaymentRequest(to: rest, chainId: chainId, amount: v == null ? null : parseNumber(v));
    }
    if (fn != 'transfer') throw FormatException('Unsupported payment request ($fn).');
    final to = query['address'];
    if (to == null || !_addr.hasMatch(to)) throw const FormatException('Token request without a recipient.');
    final v = query['uint256'];
    return PaymentRequest(to: to, chainId: chainId, token: rest, amount: v == null ? null : parseNumber(v));
  }

  /// EIP-681 numbers may use scientific notation: "2.014e18".
  static BigInt parseNumber(String s) {
    final m = RegExp(r'^(\d+)(?:\.(\d+))?(?:[eE](\d+))?$').firstMatch(s.trim());
    if (m == null) throw const FormatException('Bad amount in payment request.');
    final whole = m.group(1)!;
    final frac = m.group(2) ?? '';
    final exp = int.parse(m.group(3) ?? '0');
    if (frac.length > exp) throw const FormatException('Amount in payment request is not a whole number.');
    if (exp > 77) throw const FormatException('Amount in payment request is too large.');
    return BigInt.parse(whole + frac.padRight(exp, '0'));
  }

  /// Builds the URI for a QR code.
  static String build({required String to, required int chainId, TokenInfo? token, BigInt? amount}) {
    if (token == null) {
      return 'ethereum:$to@$chainId${amount != null ? '?value=$amount' : ''}';
    }
    return 'ethereum:${token.address}@$chainId/transfer?address=$to${amount != null ? '&uint256=$amount' : ''}';
  }

  bool get isTokenRequest => token != null;
}
