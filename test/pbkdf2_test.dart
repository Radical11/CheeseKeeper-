import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/crypto/pbkdf2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _reference(Uint8List password, Uint8List salt, int iterations, int length) =>
    (PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(salt, iterations, length)))
        .process(password);

void main() {
  group('PBKDF2-HMAC-SHA256', () {
    // Published test vectors (RFC 7914 section 11 and the widely used
    // SHA-256 versions of the RFC 6070 cases).
    final vectors = <(String, String, int, int, String)>[
      ('password', 'salt', 1, 32, '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b'),
      ('password', 'salt', 2, 32, 'ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43'),
      ('password', 'salt', 4096, 32, 'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a'),
      (
        'passwordPASSWORDpassword',
        'saltSALTsaltSALTsaltSALTsaltSALTsalt',
        4096,
        40,
        '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9'
      ),
      ('passwd', 'salt', 1, 64,
          '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783'),
    ];
    for (final (pw, salt, c, len, hex) in vectors) {
      test('vector "$pw" / "$salt" / $c iterations / $len bytes', () async {
        expect(toHex(pbkdf2Sha256Sync(_b(pw), _b(salt), c, len)), hex);
        expect(toHex(await pbkdf2Sha256(_b(pw), _b(salt), c, len)), hex);
      });
    }

    test('matches the generic implementation: long and empty passwords, odd lengths', () {
      final rng = Random(7);
      Uint8List bytes(int n) => Uint8List.fromList(List.generate(n, (_) => rng.nextInt(256)));
      for (final pwLen in [0, 1, 31, 63, 64, 65, 100, 200]) {
        for (final saltLen in [0, 16, 55, 56, 64, 120]) {
          final pw = bytes(pwLen), salt = bytes(saltLen);
          final c = 1 + rng.nextInt(40);
          final len = [1, 20, 32, 33, 64, 65][rng.nextInt(6)];
          expect(toHex(pbkdf2Sha256Sync(pw, salt, c, len)), toHex(_reference(pw, salt, c, len)),
              reason: 'password $pwLen bytes, salt $saltLen bytes, $c iterations, $len bytes');
        }
      }
    });

    test('password keys are unchanged (same A and U as before)', () async {
      final salt = Uint8List.fromList(List.generate(16, (i) => i));
      final old = _reference(_b('correct horse'), salt, 1000, 32);
      final keys = PasswordKeys.deriveSync('correct horse', salt, 1000);
      expect(keys.authKey, labelledMac(old, labelAuth));
      expect(keys.unwrapKey, labelledMac(old, labelUnwrap));
      final async = await PasswordKeys.derive('correct horse', salt, 1000);
      expect(async.authKey, keys.authKey);
      expect(async.unwrapKey, keys.unwrapKey);
    });

    test('is faster than the generic implementation', () {
      final pw = _b('a fairly ordinary password'), salt = Uint8List(16);
      const c = 20000;
      final t0 = Stopwatch()..start();
      final a = pbkdf2Sha256Sync(pw, salt, c, 32);
      final fast = t0.elapsedMicroseconds;
      final t1 = Stopwatch()..start();
      final b = _reference(pw, salt, c, 32);
      final slow = t1.elapsedMicroseconds;
      expect(a, b);
      // ignore: avoid_print
      print('PBKDF2 x$c: ${fast ~/ 1000} ms here, ${slow ~/ 1000} ms generic (${(slow / fast).toStringAsFixed(1)}x)');
      expect(fast, lessThan(slow));
    }, testOn: 'vm'); // a timing check: meaningless in a browser
  });
}
