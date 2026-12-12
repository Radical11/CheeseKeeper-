// PBKDF2-HMAC-SHA256, fast.
//
// The wallet's password key takes 600,000 PBKDF2 iterations, run on every
// unlock and payment, so its speed is what the user waits for. A generic
// HMAC hashes the 64-byte key pads again on every call: four SHA-256 blocks
// per iteration plus allocations. Here the two pads are hashed once, and
// each iteration is exactly two compressions over fixed-size blocks whose
// padding never changes: about 2.5-4x faster in the Dart VM. In a browser
// the WebCrypto implementation is used (pbkdf2_web.dart): native code, off
// the UI thread.
import 'dart:typed_data';

import 'pbkdf2_io.dart' if (dart.library.js_interop) 'pbkdf2_web.dart' as platform;

/// PBKDF2-HMAC-SHA256 of [password] (bytes), off the UI thread where the
/// platform allows it.
Future<Uint8List> pbkdf2Sha256(Uint8List password, Uint8List salt, int iterations, int length) =>
    platform.pbkdf2Sha256(password, salt, iterations, length);

const List<int> _k = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, //
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const List<int> _iv = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19, //
];

const int _mask = 0xFFFFFFFF;

/// One SHA-256 compression: [state] (8 words) absorbs the 16-word [block];
/// [w] is scratch space for the 64-word schedule.
void _compress(Uint32List state, Uint32List block, Uint32List w) {
  for (var i = 0; i < 16; i++) {
    w[i] = block[i];
  }
  for (var i = 16; i < 64; i++) {
    final a = w[i - 15], b = w[i - 2];
    final s0 = ((a >>> 7) | (a << 25)) ^ ((a >>> 18) | (a << 14)) ^ (a >>> 3);
    final s1 = ((b >>> 17) | (b << 15)) ^ ((b >>> 19) | (b << 13)) ^ (b >>> 10);
    w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & _mask;
  }
  var a = state[0], b = state[1], c = state[2], d = state[3];
  var e = state[4], f = state[5], g = state[6], h = state[7];
  for (var i = 0; i < 64; i++) {
    final s1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
    final ch = (e & f) ^ (~e & g);
    final t1 = (h + (s1 & _mask) + (ch & _mask) + _k[i] + w[i]) & _mask;
    final s0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
    final maj = (a & b) ^ (a & c) ^ (b & c);
    final t2 = ((s0 & _mask) + maj) & _mask;
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask;
  }
  state[0] = (state[0] + a) & _mask;
  state[1] = (state[1] + b) & _mask;
  state[2] = (state[2] + c) & _mask;
  state[3] = (state[3] + d) & _mask;
  state[4] = (state[4] + e) & _mask;
  state[5] = (state[5] + f) & _mask;
  state[6] = (state[6] + g) & _mask;
  state[7] = (state[7] + h) & _mask;
}

/// SHA-256 of [data], continuing from [state] after [done] bytes were
/// already hashed (a multiple of 64). Leaves the digest in [state].
void _finish(Uint32List state, int done, List<int> data, Uint32List w) {
  final total = done + data.length;
  final padded = Uint8List(((data.length + 9 + 63) ~/ 64) * 64)..setRange(0, data.length, data);
  padded[data.length] = 0x80;
  final bits = total * 8;
  for (var i = 0; i < 8; i++) {
    padded[padded.length - 1 - i] = (bits ~/ _pow2(8 * i)) & 0xff;
  }
  final block = Uint32List(16);
  for (var off = 0; off < padded.length; off += 64) {
    for (var i = 0; i < 16; i++) {
      final o = off + 4 * i;
      block[i] = (padded[o] << 24) | (padded[o + 1] << 16) | (padded[o + 2] << 8) | padded[o + 3];
    }
    _compress(state, block, w);
  }
}

int _pow2(int n) => n < 31 ? 1 << n : _pow2(n - 30) * (1 << 30);

/// PBKDF2-HMAC-SHA256 in Dart (RFC 8018), on the calling thread.
Uint8List pbkdf2Sha256Sync(Uint8List password, Uint8List salt, int iterations, int length) {
  if (iterations < 1 || length < 1) throw ArgumentError('iterations and length must be positive');
  final w = Uint32List(64);
  // The HMAC key: hashed first if longer than a block.
  var key = password;
  if (key.length > 64) {
    final s = Uint32List.fromList(_iv);
    _finish(s, 0, key, w);
    key = _bytes(s);
  }
  final pad = Uint32List(16);
  Uint32List padState(int fill) {
    final bytes = Uint8List(64)..fillRange(0, 64, fill);
    for (var i = 0; i < key.length; i++) {
      bytes[i] ^= key[i];
    }
    for (var i = 0; i < 16; i++) {
      pad[i] = (bytes[4 * i] << 24) | (bytes[4 * i + 1] << 16) | (bytes[4 * i + 2] << 8) | bytes[4 * i + 3];
    }
    bytes.fillRange(0, 64, 0);
    final s = Uint32List.fromList(_iv);
    _compress(s, pad, w);
    return s;
  }

  final inner = padState(0x36), outer = padState(0x5c);
  pad.fillRange(0, 16, 0);
  if (!identical(key, password)) key.fillRange(0, key.length, 0);

  // Blocks of the form U (8 words) || 0x80 || 0... || bit length of 64+32 bytes.
  final u = Uint32List(16)
    ..[8] = 0x80000000
    ..[15] = (64 + 32) * 8;
  final st = Uint32List(8);
  final t = Uint32List(8);
  final out = Uint8List(length);
  final blocks = (length + 31) ~/ 32;
  for (var n = 1; n <= blocks; n++) {
    // U1 = HMAC(P, salt || INT(n)): the only message of variable length.
    final msg = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt)
      ..[salt.length] = (n >>> 24) & 0xff
      ..[salt.length + 1] = (n >>> 16) & 0xff
      ..[salt.length + 2] = (n >>> 8) & 0xff
      ..[salt.length + 3] = n & 0xff;
    st.setAll(0, inner);
    _finish(st, 64, msg, w);
    u.setRange(0, 8, st);
    st.setAll(0, outer);
    _compress(st, u, w);
    u.setRange(0, 8, st);
    t.setAll(0, st);
    // U2..Uc: two compressions each.
    for (var i = 1; i < iterations; i++) {
      st.setAll(0, inner);
      _compress(st, u, w);
      u.setRange(0, 8, st);
      st.setAll(0, outer);
      _compress(st, u, w);
      u.setRange(0, 8, st);
      for (var j = 0; j < 8; j++) {
        t[j] ^= st[j];
      }
    }
    final block = _bytes(t);
    final take = length - (n - 1) * 32 < 32 ? length - (n - 1) * 32 : 32;
    out.setRange((n - 1) * 32, (n - 1) * 32 + take, block);
    block.fillRange(0, 32, 0);
  }
  for (final x in [inner, outer, u, st, t, w]) {
    x.fillRange(0, x.length, 0);
  }
  return out;
}

Uint8List _bytes(Uint32List words) {
  final out = Uint8List(words.length * 4);
  for (var i = 0; i < words.length; i++) {
    final v = words[i];
    out[4 * i] = (v >>> 24) & 0xff;
    out[4 * i + 1] = (v >>> 16) & 0xff;
    out[4 * i + 2] = (v >>> 8) & 0xff;
    out[4 * i + 3] = v & 0xff;
  }
  return out;
}
