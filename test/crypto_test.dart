import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('primitives', () {
    test('HMAC-SHA256 matches RFC 4231 test case 2 (same vector as the firmware self-test)', () {
      final mac = hmacSha256(utf8.encode('Jefe'), utf8.encode('what do ya want for nothing?'));
      expect(toHex(mac), '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
    });

    test('PBKDF2-HMAC-SHA256 matches the published vector (P="password", S="salt", c=2)', () {
      // RFC 7914 section 11 / widely published SHA-256 vectors.
      final keys = PasswordKeys.deriveSync('password', Uint8List.fromList(utf8.encode('salt')), 2);
      final p = fromHex('ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43');
      expect(keys.authKey, labelledMac(p, labelAuth));
      expect(keys.encKey, labelledMac(p, labelEnc));
      expect(keys.authKey, isNot(keys.encKey));
    });

    test('hex round trip and validation', () {
      expect(fromHex('0x00ff10'), [0, 255, 16]);
      expect(toHex([0, 255, 16]), '00ff10');
      expect(() => fromHex('abc'), throwsFormatException);
      expect(() => fromHex('zz'), throwsFormatException);
    });

    test('device secret masking round-trips', () {
      final a = randomBytes(32), nonce = randomBytes(16), s = randomBytes(32);
      final masked = xorBytes(s, labelledMac(a, labelTransport, nonce));
      expect(unmaskDeviceSecret(a, nonce, masked), s);
      expect(masked, isNot(s));
    });
  });

  group('vault', () {
    final salt = randomBytes(16);
    final keys = PasswordKeys.deriveSync('correct horse 1', salt, 1000);
    final deviceSecret = randomBytes(32);
    final pk = randomBytes(32);
    const address = '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1';

    WalletVault seal() => WalletVault.seal(
          secrets: WalletSecrets(privateKey: Uint8List.fromList(pk), mnemonic: 'a b c'),
          address: address,
          keys: keys,
          deviceSecret: deviceSecret,
          salt: salt,
          iterations: 1000,
          deviceId: 'AA:BB',
        );

    test('opens with the right password AND the right device secret', () {
      final opened = seal().open(keys, deviceSecret);
      expect(opened.privateKey, pk);
      expect(opened.mnemonic, 'a b c');
    });

    test('password alone is not enough (wrong device secret)', () {
      expect(() => seal().open(keys, randomBytes(32)), throwsA(isA<VaultException>()));
    });

    test('device alone is not enough (wrong password)', () {
      final wrong = PasswordKeys.deriveSync('wrong horse 1', salt, 1000);
      expect(() => seal().open(wrong, deviceSecret), throwsA(isA<VaultException>()));
    });

    test('tampering with the ciphertext or address is detected', () {
      final v = seal();
      final ct = Uint8List.fromList(v.ciphertext)..[0] ^= 1;
      final tampered = WalletVault(
          address: v.address, salt: v.salt, iterations: v.iterations, iv: v.iv, ciphertext: ct);
      expect(() => tampered.open(keys, deviceSecret), throwsA(isA<VaultException>()));
      final otherAddr = WalletVault(
          address: '0xFFcf8FDEE72ac11b5c542428B35EEF5769C409f0',
          salt: v.salt,
          iterations: v.iterations,
          iv: v.iv,
          ciphertext: v.ciphertext);
      expect(() => otherAddr.open(keys, deviceSecret), throwsA(isA<VaultException>()));
    });

    test('JSON round trip keeps everything needed and no plaintext secret', () {
      final v = seal();
      final json = jsonEncode(v.toJson());
      expect(json.contains(toHex(pk)), isFalse);
      final back = WalletVault.fromJson(jsonDecode(json) as Map<String, dynamic>);
      expect(back.open(keys, deviceSecret).privateKey, pk);
      expect(back.deviceId, 'AA:BB');
    });
  });

  group('HD wallet', () {
    test('Hardhat test mnemonic derives the well-known account #0', () {
      const m = 'test test test test test test test test test test test junk';
      final pk = HdWallet.privateKeyFromMnemonic(m);
      expect(toHex(pk), 'ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80');
      expect(HdWallet.addressOf(pk), '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266');
    });

    test('Ganache deterministic mnemonic derives the documented account #0', () {
      const m = 'myth like bonus scare over problem client lizard pioneer submit female collect';
      final pk = HdWallet.privateKeyFromMnemonic(m);
      expect(toHex(pk), '4f3edf983ac636a65a842ce7c78d9aa706d3b113bce9c46f30d7d21715b23b1d');
      expect(HdWallet.addressOf(pk), '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1');
    });

    test('generated mnemonics are valid 12-word phrases', () {
      final m = HdWallet.generateMnemonic();
      expect(m.split(' '), hasLength(12));
      expect(HdWallet.isValidMnemonic(m), isTrue);
      expect(HdWallet.isValidMnemonic('$m extra'), isFalse);
    });

    test('mnemonic input is normalised', () {
      expect(HdWallet.isValidMnemonic('  TEST test test test test test test test test test test   junk '), isTrue);
    });

    test('private key import validates range', () {
      expect(() => HdWallet.privateKeyFromHex('00' * 32), throwsArgumentError);
      expect(() => HdWallet.privateKeyFromHex('ff' * 32), throwsArgumentError);
      expect(() => HdWallet.privateKeyFromHex('1234'), throwsArgumentError);
      expect(HdWallet.privateKeyFromHex('0x${'11' * 32}'), hasLength(32));
    });
  });
}
