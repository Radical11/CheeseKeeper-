// Runs the app's protocol client against the real firmware core (compiled for
// the PC) and against the in-app Dart simulator, with identical expectations.
// Build the firmware simulator first:  firmware\host\build.ps1
import 'dart:async';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/device_harness.dart';

typedef HarnessFactory = Future<DeviceHarness> Function(DeviceOptions options);

void main() {
  protocolSuite('firmware core (ck_sim)', FirmwareSimHarness.start,
      skip: firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first');
  protocolSuite('Dart simulator', DartSimHarness.start);
}

Matcher deviceError(String code) =>
    throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', code));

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

    final auth = randomBytes(32);
    final otherAuth = randomBytes(32);

    test('fresh device reports itself unprovisioned', () async {
      final h = await start();
      final info = await h.client.info();
      expect(info.provisioned, isFalse);
      expect(info.protocol, 1);
      expect(info.failures, 0);
      expect(info.requiresButton, isTrue);
    });

    test('provisioning waits for the button, then hands over the secret once', () async {
      final h = await start(const DeviceOptions());
      final prompts = <int>[];
      final future = h.client.provision(auth, onButton: prompts.add);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(prompts, [30000], reason: 'device must ask for the button first');
      await h.pressButton();
      final secret = await future;
      expect(secret, hasLength(32));
      expect((await h.client.info()).provisioned, isTrue);
      await expectLater(h.client.provision(otherAuth), deviceError('already_provisioned'));
    });

    test('unlock returns the provisioned secret only with the right password', () async {
      final h = await start();
      final secret = await h.client.provision(auth);
      await h.client.verify(auth);
      expect(await h.client.unlock(auth), secret);
      await expectLater(h.client.unlock(otherAuth), deviceError('bad_proof'));
      await expectLater(h.client.verify(otherAuth), deviceError('bad_proof'));
      expect((await h.client.info()).failures, 2);
      await h.client.verify(auth);
      expect((await h.client.info()).failures, 0, reason: 'success resets the counter');
    });

    test('end to end: wallet sealed at setup opens only via the device', () async {
      final h = await start();
      final salt = randomBytes(16);
      final keys = PasswordKeys.deriveSync('hunter2hunter2', salt, 1000);
      final s = await h.client.provision(keys.authKey);
      final pk = randomBytes(32);
      final vault = WalletVault.seal(
          secrets: WalletSecrets(privateKey: Uint8List.fromList(pk)),
          address: '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1',
          keys: keys,
          deviceSecret: s,
          salt: salt,
          iterations: 1000);
      final again = PasswordKeys.deriveSync('hunter2hunter2', salt, 1000);
      final opened = vault.open(again, await h.client.unlock(again.authKey));
      expect(opened.privateKey, pk);
    });

    test('a challenge can be used only once', () async {
      final h = await start();
      await h.client.provision(auth);
      final c = await h.raw('{"id":1,"cmd":"challenge"}');
      final proof = toHex(challengeProof(auth, labelVerify, fromHex(c['nonce'] as String)));
      expect((await h.raw('{"id":2,"cmd":"verify","proof":"$proof"}'))['ok'], isTrue);
      final replay = await h.raw('{"id":3,"cmd":"verify","proof":"$proof"}');
      expect(replay['ok'], isFalse);
      expect(replay['err'], 'no_challenge');
    });

    test('a proof for one action cannot be used for another', () async {
      final h = await start();
      await h.client.provision(auth);
      final c = await h.raw('{"id":1,"cmd":"challenge"}');
      final verifyProof = toHex(challengeProof(auth, labelVerify, fromHex(c['nonce'] as String)));
      final r = await h.raw('{"id":2,"cmd":"unlock","proof":"$verifyProof"}');
      expect(r['err'], 'bad_proof');
    });

    test('button timeout aborts the unlock', () async {
      final h = await start(const DeviceOptions(buttonTimeoutMs: 300));
      final p = h.client.provision(auth);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await h.pressButton();
      await p;
      await expectLater(h.client.unlock(auth), deviceError('button_timeout'));
    });

    test('other commands are refused while a button press is pending; cancel aborts', () async {
      final h = await start(const DeviceOptions());
      final p = h.client.provision(auth);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final busy = await h.raw('{"id":99,"cmd":"challenge"}');
      expect(busy['err'], 'busy');
      final cancelled = expectLater(p, deviceError('cancelled'));
      await h.client.cancel();
      await cancelled;
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('wrong passwords lock the device out, and the counter survives a reboot', () async {
      final h = await start();
      await h.client.provision(auth);
      for (var i = 0; i < 3; i++) {
        await expectLater(h.client.verify(otherAuth), deviceError('bad_proof'));
      }
      // Third failure starts a 1 s lockout; even the right password must wait.
      await expectLater(h.client.verify(auth), deviceError('locked'));
      await h.reboot();
      final info = await h.client.info();
      expect(info.failures, 3);
      expect(info.lockedMs, greaterThan(0), reason: 'reboot restarts the delay');
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await h.client.verify(auth);
      expect((await h.client.info()).failures, 0);
    });

    test('the device erases itself after too many wrong passwords', () async {
      final h = await start(const DeviceOptions(autoButton: true, maxFailures: 4));
      await h.client.provision(auth);
      for (var i = 0; i < 3; i++) {
        await expectLater(h.client.verify(otherAuth), deviceError('bad_proof'));
      }
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await expectLater(h.client.verify(otherAuth), deviceError('wiped'));
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('wipe needs the password and the button', () async {
      final h = await start();
      await h.client.provision(auth);
      await expectLater(h.client.wipe(otherAuth), deviceError('bad_proof'));
      expect((await h.client.info()).provisioned, isTrue);
      await h.client.wipe(auth);
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('holding the button factory-resets the device', () async {
      final h = await start();
      await h.client.provision(auth);
      await h.holdButtonForReset();
      expect((await h.client.info()).provisioned, isFalse);
      await expectLater(h.client.verify(auth), deviceError('not_provisioned'));
    });

    test('malformed requests are rejected', () async {
      final h = await start();
      expect((await h.raw('not json'))['err'], 'bad_json');
      expect((await h.raw('{"id":5,"cmd":"fly"}'))['err'], 'unknown_cmd');
      expect((await h.raw('{"id":6,"cmd":"provision","auth":"abcd"}'))['err'], 'bad_param');
    });
  }, skip: skip);
}
