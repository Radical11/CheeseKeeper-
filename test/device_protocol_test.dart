// Runs the app's protocol client against the real firmware core (compiled for
// the PC) and against the in-app Dart simulator, with identical expectations.
// Build the firmware simulator first:  firmware\host\build.ps1
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/wallet/device_signer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web3dart/crypto.dart' as eth;

import 'support/device_harness.dart';

typedef HarnessFactory = Future<DeviceHarness> Function(DeviceOptions options);

void main() {
  protocolSuite('firmware core (ck_sim)', FirmwareSimHarness.start,
      skip: firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first');
  protocolSuite('Dart simulator', DartSimHarness.start);
}

Matcher deviceError(String code) =>
    throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', code));

/// A test wallet: password keys plus an Ethereum key pair.
class TestWallet {
  TestWallet([String password = 'correct horse 1'])
      : keys = PasswordKeys.deriveSync(password, salt, 1000),
        privateKey = randomBytes(32) {
    publicKey = ethPublicKey(privateKey);
  }
  static final Uint8List salt = randomBytes(16);
  final PasswordKeys keys;
  final Uint8List privateKey;
  late final Uint8List publicKey;

  Future<Uint8List> provision(CkClient c, {void Function(int)? onButton}) => c.provision(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        privateKey: Uint8List.fromList(privateKey),
        publicKey: publicKey,
        onButton: onButton,
      );

  Future<Uint8List> sign(CkClient c, Uint8List hash, {void Function(int)? onButton}) =>
      c.sign(authKey: keys.authKey, unwrapKey: keys.unwrapKey, hash: hash, onButton: onButton);
}

void protocolSuite(String name, HarnessFactory create, {String? skip}) {
  group(name, () {
    final harnesses = <DeviceHarness>[];
    Future<DeviceHarness> start([DeviceOptions o = const DeviceOptions(autoButton: true)]) async {
      final h = await create(o);
      harnesses.add(h);
      return h;
    }

    tearDown(() async {
      for (final h in harnesses) {
        await h.close();
      }
      harnesses.clear();
    });

    final wallet = TestWallet();
    final other = TestWallet('wrong horse 2');
    final hash = eth.keccak256(Uint8List.fromList(utf8.encode('pay 1 ETH to bob')));

    test('fresh device: encrypted session, unprovisioned, protocol 2', () async {
      final h = await start();
      expect(h.client.hasSession, isTrue);
      final info = await h.client.info();
      expect(info.provisioned, isFalse);
      expect(info.protocol, 2);
      expect(info.session, isTrue);
      expect(info.failures, 0);
      expect(info.requiresButton, isTrue);
      expect(h.client.helloInfo!.identity, hasLength(65));
    });

    test('sensitive commands are refused outside the encrypted session', () async {
      final h = await start();
      final r = await h.raw('{"id":7,"cmd":"challenge"}');
      expect(r['err'], 'need_session');
      final p = await h.raw('{"id":8,"cmd":"provision","auth":"${'00' * 32}"}');
      expect(p['err'], 'need_session');
    });

    test('identity is stable across reboots and checked on reconnect', () async {
      final h = await start();
      final id = h.client.helloInfo!.identity;
      await h.reboot();
      expect(h.client.helloInfo!.identity, id);
      await h.hello(expectIdentity: id);
      final fake = p256Generate().publicKey;
      await expectLater(h.hello(expectIdentity: fake), deviceError('wrong_device'));
    });

    test('pairing waits for the button and hands the key to the device', () async {
      final h = await start(const DeviceOptions());
      final asked = Completer<int>();
      final future = wallet.provision(h.client, onButton: asked.complete);
      expect(await asked.future.timeout(const Duration(seconds: 5)), 30000,
          reason: 'device must ask for the button first');
      await h.pressButton();
      expect(await future, wallet.publicKey);
      expect((await h.client.info()).provisioned, isTrue);
      await expectLater(other.provision(h.client), deviceError('already_provisioned'));
    });

    test('pairing rejects a public key that does not belong to the private key', () async {
      final h = await start();
      await expectLater(
        h.client.provision(
          authKey: wallet.keys.authKey,
          unwrapKey: wallet.keys.unwrapKey,
          privateKey: Uint8List.fromList(wallet.privateKey),
          publicKey: other.publicKey,
        ),
        deviceError('bad_param'),
      );
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('signs with the wallet key only with the right password and a button press', () async {
      final h = await start();
      await wallet.provision(h.client);
      await h.client.verify(wallet.keys.authKey);
      var prompts = 0;
      final sig = await wallet.sign(h.client, hash, onButton: (_) => prompts++);
      expect(prompts, 1);
      // The signature recovers to the wallet's public key.
      final msg = DeviceSigner.recoverable(hash, sig, wallet.publicKey);
      expect(msg.v, anyOf(27, 28));
      await expectLater(other.sign(h.client, hash), deviceError('bad_proof'));
      await expectLater(h.client.verify(other.keys.authKey), deviceError('bad_proof'));
      expect((await h.client.info()).failures, 2);
      await h.client.verify(wallet.keys.authKey);
      expect((await h.client.info()).failures, 0, reason: 'success resets the counter');
    });

    test('a valid proof with the wrong unwrap key cannot sign (needs the password, not just A)',
        () async {
      final h = await start();
      await wallet.provision(h.client);
      await expectLater(
        h.client.sign(authKey: wallet.keys.authKey, unwrapKey: randomBytes(32), hash: hash),
        deviceError('bad_proof'),
      );
      expect((await h.client.info()).failures, 1);
    });

    test('the signing proof is bound to the hash', () async {
      final h = await start();
      await wallet.provision(h.client);
      final c = await h.client.request({'cmd': 'challenge'});
      final nonce = fromHex(c['nonce'] as String);
      final otherHash = eth.keccak256(Uint8List.fromList(utf8.encode('pay 100 ETH to eve')));
      final proof = challengeProof(wallet.keys.authKey, labelSign, nonce, hash);
      await expectLater(
        h.client.request({
          'cmd': 'sign',
          'proof': toHex(proof),
          'unwrap': toHex(wallet.keys.unwrapKey),
          'hash': toHex(otherHash),
        }),
        deviceError('bad_proof'),
      );
    });

    test('a challenge can be used only once', () async {
      final h = await start();
      await wallet.provision(h.client);
      final c = await h.client.request({'cmd': 'challenge'});
      final proof = toHex(challengeProof(wallet.keys.authKey, labelVerify, fromHex(c['nonce'] as String)));
      expect((await h.client.request({'cmd': 'verify', 'proof': proof}))['ok'], isTrue);
      await expectLater(h.client.request({'cmd': 'verify', 'proof': proof}), deviceError('no_challenge'));
    });

    test('a proof for one action cannot be used for another', () async {
      final h = await start();
      await wallet.provision(h.client);
      final c = await h.client.request({'cmd': 'challenge'});
      final verifyProof =
          toHex(challengeProof(wallet.keys.authKey, labelVerify, fromHex(c['nonce'] as String)));
      await expectLater(h.client.request({'cmd': 'wipe', 'proof': verifyProof}), deviceError('bad_proof'));
    });

    test('button timeout aborts the signature', () async {
      final h = await start(const DeviceOptions(buttonTimeoutMs: 300));
      final asked = Completer<void>();
      final p = wallet.provision(h.client, onButton: (_) => asked.complete());
      await asked.future.timeout(const Duration(seconds: 5));
      await h.pressButton();
      await p;
      await expectLater(wallet.sign(h.client, hash), deviceError('button_timeout'));
    });

    test('other commands are refused while a button press is pending; cancel aborts', () async {
      final h = await start(const DeviceOptions());
      final asked = Completer<void>();
      final p = wallet.provision(h.client, onButton: (_) => asked.complete());
      await asked.future.timeout(const Duration(seconds: 5));
      await expectLater(h.client.request({'cmd': 'challenge'}), deviceError('busy'));
      final cancelled = expectLater(p, deviceError('cancelled'));
      await h.client.cancel();
      await cancelled;
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('wrong passwords lock the device out, and the counter survives a reboot', () async {
      final h = await start();
      await wallet.provision(h.client);
      for (var i = 0; i < 3; i++) {
        await expectLater(h.client.verify(other.keys.authKey), deviceError('bad_proof'));
      }
      // The third failure starts a lockout; even the right password must wait.
      await expectLater(h.client.verify(wallet.keys.authKey), deviceError('locked'));
      await h.reboot();
      final info = await h.client.info();
      expect(info.failures, 3);
      await Future<void>.delayed(const Duration(milliseconds: 650)); // fast lockout: 500 ms
      await h.client.verify(wallet.keys.authKey);
      expect((await h.client.info()).failures, 0);
    });

    test('the device erases itself after too many wrong passwords', () async {
      final h = await start(const DeviceOptions(autoButton: true, maxFailures: 4));
      await wallet.provision(h.client);
      final idBefore = h.client.helloInfo!.identity;
      for (var i = 0; i < 3; i++) {
        await expectLater(h.client.verify(other.keys.authKey), deviceError('bad_proof'));
        await Future<void>.delayed(const Duration(milliseconds: 650)); // fast lockout: 500 ms
      }
      await expectLater(h.client.verify(other.keys.authKey), deviceError('wiped'));
      final hello = await h.hello();
      expect(hello.provisioned, isFalse);
      expect(hello.identity, isNot(idBefore), reason: 'a wiped device gets a new identity');
    });

    test('wipe needs the password and the button, and rotates the identity', () async {
      final h = await start();
      await wallet.provision(h.client);
      final idBefore = h.client.helloInfo!.identity;
      await expectLater(h.client.wipe(other.keys.authKey), deviceError('bad_proof'));
      expect((await h.client.info()).provisioned, isTrue);
      await h.client.wipe(wallet.keys.authKey);
      expect(h.client.hasSession, isFalse);
      final hello = await h.hello();
      expect(hello.provisioned, isFalse);
      expect(hello.identity, isNot(idBefore));
    });

    test('holding the button factory-resets the device', () async {
      final h = await start();
      await wallet.provision(h.client);
      final idBefore = h.client.helloInfo!.identity;
      await h.holdButtonForReset();
      // The reset ends the session: the old one is refused...
      await expectLater(h.client.info(), deviceError('need_session'));
      expect(h.client.hasSession, isFalse);
      // ...and the device comes back empty, with a new identity.
      final hello = await h.client.hello();
      expect(hello.identity, isNot(idBefore));
      expect((await h.client.info()).provisioned, isFalse);
      await expectLater(h.client.verify(wallet.keys.authKey), deviceError('not_provisioned'));
      // A phone that pinned the old identity refuses the reset device.
      await expectLater(h.client.hello(expectIdentity: idBefore), deviceError('wrong_device'));
    });

    test('malformed requests are rejected', () async {
      final h = await start();
      expect((await h.raw('not json'))['err'], 'bad_json');
      expect((await h.raw('{"id":6,"cmd":"hello","epk":"abcd"}'))['err'], 'bad_param');
      final h2 = await start();
      await expectLater(h2.client.request({'cmd': 'fly'}), deviceError('unknown_cmd'));
      await expectLater(h2.client.request({'cmd': 'provision', 'auth': 'abcd'}), deviceError('bad_param'));
    });

    group('session', () {
      // Drives the handshake by hand so the test controls every byte.
      Future<SecureSession> manualHello(DeviceHarness h) async {
        final eph = p256Generate();
        final r = await h.raw(jsonEncode({'id': 1, 'cmd': 'hello', 'epk': toHex(eph.publicKey)}));
        return SecureSession.phone(
          ephemeral: eph,
          deviceEphemeral: fromHex(r['epk'] as String),
          deviceIdentity: fromHex(r['idk'] as String),
          confirmation: fromHex(r['conf'] as String),
        );
      }

      Map<String, dynamic> openReply(SecureSession s, Map<String, dynamic> line) =>
          jsonDecode(s.open(line)) as Map<String, dynamic>;

      test('sealed requests work; replies are sealed', () async {
        final h = await start();
        final s = await manualHello(h);
        final r = await h.raw(s.seal('{"id":2,"cmd":"info"}'));
        expect(r.containsKey('c'), isTrue, reason: 'reply must be encrypted');
        expect(openReply(s, r)['proto'], 2);
      });

      test('a tampered message closes the session', () async {
        final h = await start();
        final s = await manualHello(h);
        final sealed = jsonDecode(s.seal('{"id":2,"cmd":"info"}')) as Map<String, dynamic>;
        final c = sealed['c'] as String;
        sealed['c'] = '${c.substring(0, 10)}${c[10] == '0' ? '1' : '0'}${c.substring(11)}';
        expect((await h.raw(jsonEncode(sealed)))['err'], 'bad_session');
        // The device dropped the session: further sealed lines are refused.
        expect((await h.raw(s.seal('{"id":3,"cmd":"info"}')))['err'], 'need_session');
      });

      test('a replayed message is refused', () async {
        final h = await start();
        final s = await manualHello(h);
        final line = s.seal('{"id":2,"cmd":"info"}');
        openReply(s, await h.raw(line));
        expect((await h.raw(line))['err'], 'bad_session');
      });

      test('a reply from the device cannot be reflected back to it', () async {
        final h = await start();
        final s = await manualHello(h);
        final reply = await h.raw(s.seal('{"id":2,"cmd":"info"}'));
        reply['s'] = 1; // even with the expected sequence number
        expect((await h.raw(jsonEncode(reply)))['err'], 'bad_session');
      });

      test('a handshake answered by someone without the identity key fails', () async {
        final eph = p256Generate();
        final devEph = p256Generate();
        final realIdentity = p256Generate();
        final impostor = p256Generate();
        // The impostor claims the real identity but can only compute with its own key.
        final (_, conf) = SecureSession.device(
            phoneEphemeral: eph.publicKey, ephemeral: devEph, identity: impostor);
        expect(
          () => SecureSession.phone(
            ephemeral: eph,
            deviceEphemeral: devEph.publicKey,
            deviceIdentity: realIdentity.publicKey,
            confirmation: conf,
          ),
          throwsA(isA<SessionException>()),
        );
      });
    });
  }, skip: skip);
}
