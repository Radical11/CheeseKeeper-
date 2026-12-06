// Uniform Resources (Blockchain Commons BCR-2020-005): how hardware wallets
// and MetaMask put CBOR into QR codes.
//
//   ur:<type>/<bytewords>                      one QR code
//   ur:<type>/<seq>-<count>/<bytewords>        one frame of an animated QR
//
// Bytewords ("minimal" style) spell each byte as two letters and end with a
// CRC-32. Large payloads are split into fragments and sent as an endless
// fountain-coded sequence: frames 1..count carry one fragment each, later
// frames carry the XOR of a pseudo-random set of fragments, so a scanner that
// missed some frames still completes. URDecoder solves the fragments by
// Gaussian elimination over GF(2), which accepts any frames in any order.
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import 'cbor.dart';

class UrException implements Exception {
  UrException(this.message);
  final String message;
  @override
  String toString() => message;
}

class UR {
  const UR(this.type, this.cbor);
  final String type; // e.g. "eth-sign-request"
  final Uint8List cbor;
}

// --------------------------------------------------------------- CRC-32 --

final Uint32List _crcTable = () {
  final t = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    t[n] = c;
  }
  return t;
}();

int crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (final b in data) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

// ------------------------------------------------------------ bytewords --

// The 256 bytewords (BCR-2020-012), in order.
final List<String> _wordList = () {
  const all = [
    'able', 'acid', 'also', 'apex', 'aqua', 'arch', 'atom', 'aunt', 'away', 'axis', 'back', 'bald', 'barn', 'belt',
    'beta', 'bias', 'blue', 'body', 'brag', 'brew', 'bulb', 'buzz', 'calm', 'cash', 'cats', 'chef', 'city', 'claw',
    'code', 'cola', 'cook', 'cost', 'crux', 'curl', 'cusp', 'cyan', 'dark', 'data', 'days', 'deli', 'dice', 'diet',
    'door', 'down', 'draw', 'drop', 'drum', 'dull', 'duty', 'each', 'easy', 'echo', 'edge', 'epic', 'even', 'exam',
    'exit', 'eyes', 'fact', 'fair', 'fern', 'figs', 'film', 'fish', 'fizz', 'flap', 'flew', 'flux', 'foxy', 'free',
    'frog', 'fuel', 'fund', 'gala', 'game', 'gear', 'gems', 'gift', 'girl', 'glow', 'good', 'gray', 'grim', 'guru',
    'gush', 'gyro', 'half', 'hang', 'hard', 'hawk', 'heat', 'help', 'high', 'hill', 'holy', 'hope', 'horn', 'huts',
    'iced', 'idea', 'idle', 'inch', 'inky', 'into', 'iris', 'iron', 'item', 'jade', 'jazz', 'join', 'jolt', 'jowl',
    'judo', 'jugs', 'jump', 'junk', 'jury', 'keep', 'keno', 'kept', 'keys', 'kick', 'kiln', 'king', 'kite', 'kiwi',
    'knob', 'lamb', 'lava', 'lazy', 'leaf', 'legs', 'liar', 'limp', 'lion', 'list', 'logo', 'loud', 'love', 'luau',
    'luck', 'lung', 'main', 'many', 'math', 'maze', 'memo', 'menu', 'meow', 'mild', 'mint', 'miss', 'monk', 'nail',
    'navy', 'need', 'news', 'next', 'noon', 'note', 'numb', 'obey', 'oboe', 'omit', 'onyx', 'open', 'oval', 'owls',
    'paid', 'part', 'peck', 'play', 'plus', 'poem', 'pool', 'pose', 'puff', 'puma', 'purr', 'quad', 'quiz', 'race',
    'ramp', 'real', 'redo', 'rich', 'road', 'rock', 'roof', 'ruby', 'ruin', 'runs', 'rust', 'safe', 'saga', 'scar',
    'sets', 'silk', 'skew', 'slot', 'soap', 'solo', 'song', 'stub', 'surf', 'swan', 'taco', 'task', 'taxi', 'tent',
    'tied', 'time', 'tiny', 'toil', 'tomb', 'toys', 'trip', 'tuna', 'twin', 'ugly', 'undo', 'unit', 'urge', 'user',
    'vast', 'very', 'veto', 'vial', 'vibe', 'view', 'visa', 'void', 'vows', 'wall', 'wand', 'warm', 'wasp', 'wave',
    'waxy', 'webs', 'what', 'when', 'whiz', 'wolf', 'work', 'yank', 'yawn', 'yell', 'yoga', 'yurt', 'zaps', 'zero',
    'zest', 'zinc', 'zone', 'zoom',
  ];
  assert(all.length == 256 && all.toSet().length == 256);
  return all;
}();

// Minimal style: first and last letter of each word.
final List<String> _minimal = [for (final w in _wordList) '${w[0]}${w[3]}'];
final Map<String, int> _minimalIndex = {for (var i = 0; i < 256; i++) _minimal[i]: i};

String bytewordsEncode(Uint8List data) {
  final crc = crc32(data);
  final all = [...data, (crc >> 24) & 0xFF, (crc >> 16) & 0xFF, (crc >> 8) & 0xFF, crc & 0xFF];
  return all.map((b) => _minimal[b]).join();
}

Uint8List bytewordsDecode(String text) {
  final s = text.toLowerCase();
  if (s.length.isOdd || s.length < 10) throw UrException('Not a valid QR payload (length).');
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final v = _minimalIndex[s.substring(2 * i, 2 * i + 2)];
    if (v == null) throw UrException('Not a valid QR payload (characters).');
    out[i] = v;
  }
  final body = out.sublist(0, out.length - 4);
  final crc = (out[out.length - 4] << 24) | (out[out.length - 3] << 16) | (out[out.length - 2] << 8) | out[out.length - 1];
  if (crc32(body) != crc) throw UrException('QR payload is damaged (checksum).');
  return body;
}

// ---------------------------------------------------------------- encode --

/// A single-part UR, upper case (denser QR codes; URs ignore case).
String urEncode(UR ur) => 'UR:${ur.type.toUpperCase()}/${bytewordsEncode(ur.cbor).toUpperCase()}';

// ---------------------------------------------------------------- decode --

/// Collects the frames of a UR (one QR code, or an animated sequence) and
/// assembles the message.
class URDecoder {
  URDecoder({this.maxMessageLength = 64 * 1024, this.maxFragments = 1024});

  final int maxMessageLength;
  final int maxFragments;

  String? _type;
  UR? _result;
  int? _seqLen, _messageLen, _checksum, _fragmentLen;
  final Map<int, _Row> _pivots = {};
  final Set<int> _seen = {};

  bool get isComplete => _result != null;
  UR? get result => _result;
  String? get type => _type;

  /// 0..1 while an animated code is being collected.
  double get progress {
    if (_result != null) return 1;
    final n = _seqLen;
    if (n == null || n == 0) return 0;
    return _pivots.length / n;
  }

  int? get expectedParts => _seqLen;
  int get receivedParts => _pivots.length;

  /// Feeds one scanned QR string. Returns true if it was a UR frame that
  /// belongs to this message (complete or not); throws UrException for a
  /// malformed or inconsistent frame.
  bool receive(String text) {
    if (_result != null) return true;
    final s = text.trim().toLowerCase();
    if (!s.startsWith('ur:')) throw UrException('This QR code is not a wallet request.');
    final parts = s.substring(3).split('/');
    final type = parts[0];
    if (!RegExp(r'^[a-z0-9-]+$').hasMatch(type)) throw UrException('Not a valid QR payload (type).');
    if (_type != null && _type != type) throw UrException('A different QR code was mixed in.');
    if (parts.length == 2) {
      _type = type;
      _result = UR(type, bytewordsDecode(parts[1]));
      return true;
    }
    if (parts.length != 3) throw UrException('Not a valid QR payload (layout).');
    final seq = RegExp(r'^(\d+)-(\d+)$').firstMatch(parts[1]);
    if (seq == null) throw UrException('Not a valid QR payload (sequence).');
    _type = type;
    _receivePart(bytewordsDecode(parts[2]), int.parse(seq[1]!), int.parse(seq[2]!));
    return true;
  }

  void _receivePart(Uint8List cbor, int seqNumHint, int seqLenHint) {
    final p = cborDecode(cbor);
    if (p is! List || p.length != 5) throw UrException('Not a valid animated QR frame.');
    final seqNum = p[0], seqLen = p[1], messageLen = p[2], checksum = p[3], data = p[4];
    if (seqNum is! int || seqLen is! int || messageLen is! int || checksum is! int || data is! Uint8List) {
      throw UrException('Not a valid animated QR frame.');
    }
    if (seqNum != seqNumHint || seqLen != seqLenHint || seqNum < 1 || seqLen < 1) {
      throw UrException('Animated QR frame numbering is inconsistent.');
    }
    if (seqLen > maxFragments || messageLen > maxMessageLength || messageLen < 1 || data.isEmpty) {
      throw UrException('This QR request is too large.');
    }
    if (_seqLen == null) {
      if ((data.length * seqLen) < messageLen || data.length * (seqLen - 1) >= messageLen + data.length) {
        throw UrException('Animated QR frame sizes are inconsistent.');
      }
      _seqLen = seqLen;
      _messageLen = messageLen;
      _checksum = checksum;
      _fragmentLen = data.length;
    } else if (seqLen != _seqLen || messageLen != _messageLen || checksum != _checksum || data.length != _fragmentLen) {
      throw UrException('Frames from two different QR codes were mixed.');
    }
    if (!_seen.add(seqNum)) return;
    final indexes = chooseFragments(seqNum, seqLen, checksum);
    _addRow(_Row(_maskOf(indexes, seqLen), Uint8List.fromList(data)));
    if (_pivots.length == seqLen) _solve();
  }

  static List<bool> _maskOf(Iterable<int> indexes, int n) {
    final m = List<bool>.filled(n, false);
    for (final i in indexes) {
      m[i] = true;
    }
    return m;
  }

  // Gaussian elimination: each stored row has a distinct lowest set bit.
  void _addRow(_Row row) {
    while (true) {
      final low = row.mask.indexOf(true);
      if (low < 0) return; // nothing new in this frame
      final pivot = _pivots[low];
      if (pivot == null) {
        _pivots[low] = row;
        return;
      }
      row.xor(pivot);
    }
  }

  void _solve() {
    final n = _seqLen!;
    final fragments = List<Uint8List?>.filled(n, null);
    for (var p = n - 1; p >= 0; p--) {
      final row = _pivots[p]!;
      final data = Uint8List.fromList(row.data);
      for (var b = p + 1; b < n; b++) {
        if (row.mask[b]) {
          final f = fragments[b]!;
          for (var i = 0; i < data.length; i++) {
            data[i] ^= f[i];
          }
        }
      }
      fragments[p] = data;
    }
    final joined = BytesBuilder(copy: false);
    for (final f in fragments) {
      joined.add(f!);
    }
    final message = joined.toBytes().sublist(0, _messageLen!);
    if (crc32(message) != _checksum) {
      _pivots.clear();
      _seen.clear();
      throw UrException('The animated QR code did not add up (checksum). Scan it again.');
    }
    _result = UR(_type!, message);
  }
}

class _Row {
  _Row(this.mask, this.data);
  final List<bool> mask;
  final Uint8List data;

  void xor(_Row o) {
    for (var i = 0; i < mask.length; i++) {
      mask[i] = mask[i] != o.mask[i];
    }
    for (var i = 0; i < data.length; i++) {
      data[i] ^= o.data[i];
    }
  }
}

// ------------------------------------------------------- fountain choice --
//
// Which fragments a frame carries. Must match the reference implementation
// bit for bit: Xoshiro256** seeded with SHA-256(seqNum || checksum), a
// degree drawn with Vose's alias method from weights 1/1 .. 1/n, then the
// first `degree` entries of a seeded shuffle.

final BigInt _mask64 = (BigInt.one << 64) - BigInt.one;

class _Xoshiro256 {
  _Xoshiro256(Uint8List seed) {
    for (var i = 0; i < 4; i++) {
      var v = BigInt.zero;
      for (var n = 0; n < 8; n++) {
        v = (v << 8) | BigInt.from(seed[i * 8 + n]);
      }
      s[i] = v;
    }
  }

  final List<BigInt> s = List.filled(4, BigInt.zero);

  static BigInt _rotl(BigInt x, int k) => ((x << k) | (x >> (64 - k))) & _mask64;

  BigInt next() {
    final result = (_rotl((s[1] * BigInt.from(5)) & _mask64, 7) * BigInt.from(9)) & _mask64;
    final t = (s[1] << 17) & _mask64;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = _rotl(s[3], 45);
    return result;
  }

  double nextDouble() => next().toDouble() / 18446744073709551616.0; // 2^64

  int nextInt(int low, int high) => (nextDouble() * (high - low + 1)).floor() + low;
}

class _RandomSampler {
  _RandomSampler(List<double> probs) {
    final n = probs.length;
    final sum = probs.fold<double>(0, (a, b) => a + b);
    final p = [for (final x in probs) x * n / sum];
    final small = <int>[], large = <int>[];
    for (var i = n - 1; i >= 0; i--) {
      if (p[i] < 1) {
        small.add(i);
      } else {
        large.add(i);
      }
    }
    _probs = List<double>.filled(n, 0);
    _aliases = List<int>.filled(n, 0);
    while (small.isNotEmpty && large.isNotEmpty) {
      final a = small.removeLast();
      final g = large.removeLast();
      _probs[a] = p[a];
      _aliases[a] = g;
      p[g] += p[a] - 1;
      if (p[g] < 1) {
        small.add(g);
      } else {
        large.add(g);
      }
    }
    while (large.isNotEmpty) {
      _probs[large.removeLast()] = 1;
    }
    while (small.isNotEmpty) {
      _probs[small.removeLast()] = 1;
    }
  }

  late final List<double> _probs;
  late final List<int> _aliases;

  int next(_Xoshiro256 rng) {
    final r1 = rng.nextDouble();
    final r2 = rng.nextDouble();
    final i = (_probs.length * r1).floor();
    return r2 < _probs[i] ? i : _aliases[i];
  }
}

/// The fragment indexes (0-based) carried by frame [seqNum].
Set<int> chooseFragments(int seqNum, int seqLen, int checksum) {
  if (seqNum <= seqLen) return {seqNum - 1};
  final seed = Uint8List(8);
  final bd = ByteData.sublistView(seed);
  bd.setUint32(0, seqNum);
  bd.setUint32(4, checksum);
  final digest = SHA256Digest().process(seed);
  final rng = _Xoshiro256(digest);
  final degree = _RandomSampler([for (var i = 1; i <= seqLen; i++) 1.0 / i]).next(rng) + 1;
  final remaining = [for (var i = 0; i < seqLen; i++) i];
  final shuffled = <int>[];
  while (remaining.isNotEmpty) {
    shuffled.add(remaining.removeAt(rng.nextInt(0, remaining.length - 1)));
  }
  return shuffled.take(degree).toSet();
}
