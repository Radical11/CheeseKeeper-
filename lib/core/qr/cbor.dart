// Minimal CBOR (RFC 8949) for the QR codes MetaMask exchanges with hardware
// wallets (ERC-4527 / Blockchain Commons UR). Only what those payloads use:
// unsigned and negative integers, byte and text strings, arrays, maps, tags,
// booleans and null. Definite lengths only.
//
// The decoder reads data that came from a QR code, i.e. from anyone: it
// checks every length against the input, limits nesting and refuses
// anything it does not understand.
import 'dart:convert';
import 'dart:typed_data';

class CborException implements Exception {
  CborException(this.message);
  final String message;
  @override
  String toString() => 'CBOR: $message';
}

/// A tagged value, e.g. tag 37 (UUID) around a byte string.
class CborTag {
  const CborTag(this.tag, this.value);
  final int tag;
  final Object? value;

  @override
  bool operator ==(Object other) => other is CborTag && other.tag == tag && _deepEq(other.value, value);
  @override
  int get hashCode => Object.hash(tag, value);
  @override
  String toString() => 'CborTag($tag, $value)';
}

bool _deepEq(Object? a, Object? b) {
  if (a is Uint8List && b is Uint8List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEq(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !_deepEq(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}

// ------------------------------------------------------------------ encode --

/// Encodes int, BigInt (non-negative, up to 64 bits), bool, null, String,
/// Uint8List, List, Map (int or String keys, in insertion order) and CborTag.
Uint8List cborEncode(Object? value) {
  final out = BytesBuilder(copy: false);
  _encode(value, out);
  return out.toBytes();
}

void _head(int major, BigInt n, BytesBuilder out) {
  final m = major << 5;
  if (n < BigInt.from(24)) {
    out.addByte(m | n.toInt());
  } else if (n < BigInt.from(0x100)) {
    out.add([m | 24, n.toInt()]);
  } else if (n < BigInt.from(0x10000)) {
    out.add([m | 25, (n >> 8).toInt() & 0xFF, n.toInt() & 0xFF]);
  } else if (n < BigInt.from(0x100000000)) {
    final v = n.toInt();
    out.add([m | 26, (v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]);
  } else if (n < BigInt.one << 64) {
    out.addByte(m | 27);
    for (var i = 7; i >= 0; i--) {
      out.addByte(((n >> (8 * i)) & BigInt.from(0xFF)).toInt());
    }
  } else {
    throw CborException('integer too large');
  }
}

void _encode(Object? v, BytesBuilder out) {
  if (v == null) {
    out.addByte(0xF6);
  } else if (v is bool) {
    out.addByte(v ? 0xF5 : 0xF4);
  } else if (v is int) {
    if (v >= 0) {
      _head(0, BigInt.from(v), out);
    } else {
      _head(1, BigInt.from(-1 - v), out);
    }
  } else if (v is BigInt) {
    if (v.isNegative) throw CborException('negative BigInt');
    _head(0, v, out);
  } else if (v is Uint8List) {
    _head(2, BigInt.from(v.length), out);
    out.add(v);
  } else if (v is String) {
    final b = utf8.encode(v);
    _head(3, BigInt.from(b.length), out);
    out.add(b);
  } else if (v is List) {
    _head(4, BigInt.from(v.length), out);
    for (final e in v) {
      _encode(e, out);
    }
  } else if (v is Map) {
    _head(5, BigInt.from(v.length), out);
    v.forEach((k, e) {
      _encode(k, out);
      _encode(e, out);
    });
  } else if (v is CborTag) {
    _head(6, BigInt.from(v.tag), out);
    _encode(v.value, out);
  } else {
    throw CborException('cannot encode ${v.runtimeType}');
  }
}

// ------------------------------------------------------------------ decode --

/// Decodes exactly one CBOR item filling all of [data]. Integers come back
/// as int (as BigInt above 2^53), byte strings as Uint8List, maps as
/// Map<Object, Object?>.
Object? cborDecode(Uint8List data, {int maxDepth = 16}) {
  final r = _Reader(data, maxDepth);
  final v = r.item(0);
  if (r.pos != data.length) throw CborException('trailing bytes');
  return v;
}

class _Reader {
  _Reader(this.data, this.maxDepth);
  final Uint8List data;
  final int maxDepth;
  int pos = 0;

  int _byte() {
    if (pos >= data.length) throw CborException('truncated');
    return data[pos++];
  }

  BigInt _arg(int info) {
    if (info < 24) return BigInt.from(info);
    final n = switch (info) { 24 => 1, 25 => 2, 26 => 4, 27 => 8, _ => throw CborException('unsupported length encoding') };
    var v = BigInt.zero;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | BigInt.from(_byte());
    }
    return v;
  }

  int _len(int info) {
    final n = _arg(info);
    if (n > BigInt.from(data.length - pos)) throw CborException('length beyond the data');
    return n.toInt();
  }

  Object? item(int depth) {
    if (depth > maxDepth) throw CborException('nested too deeply');
    final ib = _byte();
    final major = ib >> 5, info = ib & 0x1F;
    switch (major) {
      case 0:
        final n = _arg(info);
        return n.isValidInt && n <= BigInt.from(9007199254740991) ? n.toInt() : n;
      case 1:
        final n = _arg(info);
        if (n > BigInt.from(9007199254740990)) throw CborException('negative integer too large');
        return -1 - n.toInt();
      case 2:
        final n = _len(info);
        final b = Uint8List.fromList(data.sublist(pos, pos + n));
        pos += n;
        return b;
      case 3:
        final n = _len(info);
        final s = utf8.decode(data.sublist(pos, pos + n));
        pos += n;
        return s;
      case 4:
        final n = _len(info); // each item takes at least one byte
        return [for (var i = 0; i < n; i++) item(depth + 1)];
      case 5:
        final n = _len(info);
        final m = <Object, Object?>{};
        for (var i = 0; i < n; i++) {
          final k = item(depth + 1);
          if (k == null || k is List || k is Map) throw CborException('unsupported map key');
          if (m.containsKey(k)) throw CborException('duplicate map key');
          m[k] = item(depth + 1);
        }
        return m;
      case 6:
        final t = _arg(info);
        if (!t.isValidInt) throw CborException('tag too large');
        return CborTag(t.toInt(), item(depth + 1));
      default: // 7
        return switch (info) {
          20 => false,
          21 => true,
          22 => null,
          _ => throw CborException('unsupported simple value or float'),
        };
    }
  }
}
