import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/tx_policy.dart';
import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/wallet/device_signer.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web3dart/crypto.dart' as eth;
import 'package:web3dart/web3dart.dart';

void main() {
  group('primitives', () {
    test('HMAC-SHA256 matches RFC 4231 test case 2 (same vector as the firmware self-test)', () {
      final mac = hmacSha256(utf8.encode('Jefe'), utf8.encode('what do ya want for nothing?'));
      expect(toHex(mac), '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
    });

    test('a key share returned as a read-only buffer (as the Android keystore does) still works', () async {
      // Regression: on a real phone the keystore HMAC comes back through a
      // platform channel as a read-only view, and wiping it threw.
      final salt = Uint8List.fromList(utf8.encode('salt'));
      Future<Uint8List> share(Uint8List input) async => hmacSha256(utf8.encode('k'), input).asUnmodifiableView();
      final keys = await PasswordKeys.derive('password', salt, 2, share: share);
      final again = PasswordKeys.deriveSync('password', salt, 2,
          share: (input) => hmacSha256(utf8.encode('k'), input).asUnmodifiableView());
      expect(keys.authKey, again.authKey);
      keys.dispose();
      expect(() => wipe(Uint8List(4).asUnmodifiableView()), returnsNormally);
    });

    test('PBKDF2-HMAC-SHA256 matches the published vector (P="password", S="salt", c=2)', () {
      final keys = PasswordKeys.deriveSync('password', Uint8List.fromList(utf8.encode('salt')), 2);
      final p = fromHex('ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43');
      expect(keys.authKey, labelledMac(p, labelAuth));
      expect(keys.unwrapKey, labelledMac(p, labelUnwrap));
      expect(keys.authKey, isNot(keys.unwrapKey));
    });

    test('HKDF-SHA256 matches RFC 5869 test case 1', () {
      final okm = hkdf(fromHex('000102030405060708090a0b0c'), fromHex('0b' * 22),
          fromHex('f0f1f2f3f4f5f6f7f8f9'), 42);
      expect(toHex(okm),
          '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
    });

    test('AES-256-GCM matches the GCM spec test cases 13 and 14', () {
      final key = Uint8List(32), iv = Uint8List(12), aad = Uint8List(0);
      expect(toHex(aesGcm(true, key, iv, aad, Uint8List(0))), '530f8afbc74536b9a963b4f1c4cb738b');
      expect(toHex(aesGcm(true, key, iv, aad, Uint8List(16))),
          'cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919');
    });

    test('P-256 ECDH agrees on both sides and rejects points off the curve', () {
      final a = p256Generate(), b = p256Generate();
      expect(p256Ecdh(a.privateKey, b.publicKey), p256Ecdh(b.privateKey, a.publicKey));
      final bad = Uint8List.fromList(b.publicKey)..[64] ^= 1;
      expect(() => p256Ecdh(a.privateKey, bad), throwsFormatException);
    });

    test('keccak-256 (Ethereum) known vectors, including a two-block input', () {
      expect(toHex(eth.keccak256(Uint8List(0))),
          'c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
      expect(toHex(eth.keccak256(Uint8List.fromList(utf8.encode('abc')))),
          '4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45');
    });

    test('signing policy decodes the EIP-155 spec example like the firmware does', () {
      final tx = fromHex('ec098504a817c800825208943535353535353535353535353535353535353535'
          '880de0b6b3a764000080018080');
      expect(toHex(eth.keccak256(tx)),
          'daf5a779ae972f972197303d7b574746c7ef83eadac0f2791ad23db92e4c8e53');
      final s = parseUnsignedTx(tx);
      expect(s.toJson(), {
        'type': 0,
        'chain': '1',
        'nonce': '9',
        'to': '0x${'35' * 20}',
        'token': false,
        'recipient': '0x${'35' * 20}',
        'amount': '1000000000000000000',
        'fee': '420000000000000',
      });
    });

    test('hex round trip and validation', () {
      expect(fromHex('0x00ff10'), [0, 255, 16]);
      expect(toHex([0, 255, 16]), '00ff10');
      expect(() => fromHex('abc'), throwsFormatException);
      expect(() => fromHex('zz'), throwsFormatException);
    });
  });

  group('session', () {
    (SecureSession, SecureSession) pair() {
      final phoneEph = p256Generate(), devEph = p256Generate(), id = p256Generate();
      final (device, conf) =
          SecureSession.device(phoneEphemeral: phoneEph.publicKey, ephemeral: devEph, identity: id);
      final phone = SecureSession.phone(
          ephemeral: phoneEph,
          deviceEphemeral: devEph.publicKey,
          deviceIdentity: id.publicKey,
          confirmation: conf);
      return (phone, device);
    }

    Map<String, dynamic> j(String line) => jsonDecode(line) as Map<String, dynamic>;

    test('messages flow both ways', () {
      final (phone, device) = pair();
      expect(device.open(j(phone.seal('{"cmd":"info"}'))), '{"cmd":"info"}');
      expect(phone.open(j(device.seal('{"ok":true}'))), '{"ok":true}');
      expect(device.open(j(phone.seal('second'))), 'second');
    });

    test('replay, reordering and reflection are rejected', () {
      final (phone, device) = pair();
      final first = j(phone.seal('one'));
      final second = j(phone.seal('two'));
      expect(() => device.open(second), throwsA(isA<SessionException>()));
      expect(device.open(first), 'one');
      expect(() => device.open(first), throwsA(isA<SessionException>()));
      final mine = j(phone.seal('three'));
      mine['s'] = 0;
      expect(() => phone.open(mine), throwsA(isA<SessionException>()), reason: 'reflection');
    });

    test('a paired session needs the phone pairing key the device knows', () {
      final phoneEph = p256Generate(), devEph = p256Generate(), id = p256Generate();
      final pairing = p256Generate(), stranger = p256Generate();
      final (device, conf) = SecureSession.device(
          phoneEphemeral: phoneEph.publicKey,
          ephemeral: devEph,
          identity: id,
          phonePairing: pairing.publicKey);
      final phone = SecureSession.phone(
          ephemeral: phoneEph,
          deviceEphemeral: devEph.publicKey,
          deviceIdentity: id.publicKey,
          confirmation: conf,
          pairing: pairing);
      expect(device.open(j(phone.seal('hi'))), 'hi');
      for (final wrong in [stranger, null]) {
        expect(
          () => SecureSession.phone(
              ephemeral: phoneEph,
              deviceEphemeral: devEph.publicKey,
              deviceIdentity: id.publicKey,
              confirmation: conf,
              pairing: wrong),
          throwsA(isA<SessionException>()),
        );
      }
    });

    test('a pairing key survives a round trip through its private scalar', () {
      final k = p256Generate();
      final back = P256KeyPair.fromPrivate(k.privateKey);
      expect(back.publicKey, k.publicKey);
      expect(() => P256KeyPair.fromPrivate(Uint8List(32)), throwsFormatException);
    });

    test('identity fingerprint is short and stable', () {
      final id = p256Generate().publicKey;
      expect(identityFingerprint(id), matches(RegExp(r'^[0-9A-F]{4}(-[0-9A-F]{4}){3}$')));
      expect(identityFingerprint(id), identityFingerprint(Uint8List.fromList(id)));
    });
  });

  group('wallet record', () {
    test('JSON round trip; holds no wallet secret', () {
      final pk = randomBytes(32);
      final r = WalletRecord(
        address: HdWallet.addressOf(pk),
        publicKey: ethPublicKey(pk),
        salt: randomBytes(16),
        iterations: 1000,
        deviceId: 'AA:BB',
        deviceIdentity: p256Generate().publicKey,
        pairingKey: p256Generate(),
        deviceName: 'CheeseKeeper-1A2B',
      );
      final json = jsonEncode(r.toJson());
      expect(json.contains(toHex(pk)), isFalse);
      final back = WalletRecord.fromJson(jsonDecode(json) as Map<String, dynamic>);
      expect(back.address, r.address);
      expect(back.publicKey, r.publicKey);
      expect(back.deviceIdentity, r.deviceIdentity);
      expect(back.deviceFingerprint, r.deviceFingerprint);
      expect(back.pairingKey.publicKey, r.pairingKey.publicKey);
    });

    test('older records are refused with a clear message', () {
      expect(() => WalletRecord.fromJson({'v': 1}), throwsA(isA<WalletRecordException>()));
      expect(() => WalletRecord.fromJson({'v': 2}), throwsA(isA<WalletRecordException>()));
    });
  });

  group('device signatures -> raw transactions', () {
    final pk = HdWallet.privateKeyFromHex('4f3edf983ac636a65a842ce7c78d9aa706d3b113bce9c46f30d7d21715b23b1d');
    final pub = ethPublicKey(pk);
    final to = EthereumAddress.fromHex('0xFFcf8FDEE72ac11b5c542428B35EEF5769C409f0');

    // What the device returns: r||s, possibly with a high s (PSA does not normalise).
    Uint8List deviceSig(Uint8List hash, {bool highS = false}) {
      final s = eth.sign(hash, pk);
      final n = BigInt.parse('fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141', radix: 16);
      final sv = highS ? n - s.s : s.s;
      return Uint8List.fromList([
        ...bigIntTo32(s.r),
        ...bigIntTo32(sv),
      ]);
    }

    for (final eip1559 in [false, true]) {
      for (final highS in [false, true]) {
        test('${eip1559 ? 'EIP-1559' : 'legacy'} tx${highS ? ' (high s)' : ''} matches web3dart signing', () {
          final tx = Transaction(
            from: EthPrivateKey(pk).address,
            to: to,
            value: EtherAmount.inWei(BigInt.from(1234567)),
            data: Uint8List(0),
            maxGas: 21000,
            nonce: 7,
            gasPrice: eip1559 ? null : EtherAmount.inWei(BigInt.from(2000000000)),
            maxFeePerGas: eip1559 ? EtherAmount.inWei(BigInt.from(3000000000)) : null,
            maxPriorityFeePerGas: eip1559 ? EtherAmount.inWei(BigInt.from(1000000000)) : null,
          );
          final unsigned = UnsignedTx(tx, 1337);
          final raw = DeviceSigner.assemble(unsigned, deviceSig(unsigned.hash, highS: highS), pub);
          var reference = signTransactionRaw(tx, EthPrivateKey(pk), chainId: 1337);
          if (eip1559) reference = prependTransactionType(0x02, reference);
          expect(eth.bytesToHex(raw), eth.bytesToHex(reference));
        });
      }
    }

    test('a signature from another key is refused', () {
      final unsigned = UnsignedTx(
          Transaction(to: to, value: EtherAmount.zero(), maxGas: 21000, nonce: 0,
              gasPrice: EtherAmount.inWei(BigInt.one)),
          1);
      final other = ethPublicKey(randomBytes(32));
      expect(() => DeviceSigner.assemble(unsigned, deviceSig(unsigned.hash), other), throwsStateError);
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
