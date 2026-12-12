// Protocol 4 seen from the app: the phone key share, the phone's copy of the
// signing log and cooling-off, through WalletService against the firmware
// core (ck_sim) and the in-app simulator.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/crypto/phone_share.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/services/signing_log.dart';
import 'package:cheese_keeper/core/services/wallet_service.dart';
import 'package:cheese_keeper/core/wallet/device_signer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/crypto.dart' show keccak256;
import 'package:web3dart/web3dart.dart';

import 'support/device_harness.dart';

const _password = 'correct horse 1';

Uint8List _tx({int nonce = 0, String to = '0x00000000000000000000000000000000000b0b00'}) => UnsignedTx(
      Transaction(
        to: EthereumAddress.fromHex(to),
        value: EtherAmount.inWei(BigInt.from(10).pow(15)),
        maxGas: 21000,
        nonce: nonce,
        maxFeePerGas: EtherAmount.inWei(BigInt.from(3000000000)),
        maxPriorityFeePerGas: EtherAmount.inWei(BigInt.from(1000000000)),
      ),
      1337,
    ).payload;

Matcher _deviceError(String code) =>
    throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', code));

void main() {
  final suites = <(String, Future<DeviceHarness> Function(DeviceOptions), String?)>[
    (
      'firmware core (ck_sim)',
      FirmwareSimHarness.start,
      firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first'
    ),
    ('Dart simulator', DartSimHarness.start, null),
  ];
  for (final (name, create, skip) in suites) {
    group(name, () {
      final harnesses = <DeviceHarness>[];
      setUp(() {
        SharedPreferences.setMockInitialValues({});
        PhoneShare.forceSoftware = true; // flutter test reports Android, without a keystore
      });
      tearDown(() async {
        for (final h in harnesses) {
          await h.close();
        }
        harnesses.clear();
      });

      Future<(DeviceHarness, WalletRecord)> setup(
          [DeviceOptions o = const DeviceOptions(autoButton: true)]) async {
        final h = await create(o);
        harnesses.add(h);
        final record = await WalletService.createWallet(
          client: h.client,
          password: _password,
          privateKey: randomBytes(32),
          hasMnemonic: false,
          deviceId: 'test',
          iterations: 1000,
        );
        h.pairing = record.pairingKey;
        return (h, record);
      }

      Future<DeviceSignature> sign(DeviceHarness h, WalletRecord r, Uint8List tx) =>
          WalletService.signTransaction(
              client: h.client, record: r, password: _password, transaction: tx);

      test('setup mixes in a phone share: the password alone no longer opens the device',
          () async {
        final (h, record) = await setup();
        expect(record.share, 'software', reason: 'no Android keystore in tests');
        expect(record.shareAlias, startsWith('prefs:'));
        final again = WalletRecord.fromJson(
            jsonDecode(jsonEncode(record.toJson())) as Map<String, dynamic>);
        expect(again.share, record.share);
        expect(again.shareAlias, record.shareAlias);
        expect((await h.client.info()).share, 'software');
        await WalletService.login(client: h.client, record: record, password: _password);
        // Someone with the password but not this phone's share:
        final bare = PasswordKeys.deriveSync(_password, record.salt, record.iterations);
        await expectLater(h.client.verify(bare.authKey), _deviceError('bad_proof'));
        // A lost share is reported as such, and costs no password attempt.
        await PhoneShare.of(record)!.delete();
        await expectLater(
            WalletService.login(client: h.client, record: record, password: _password),
            throwsA(isA<PhoneShareException>()));
        expect((await h.client.info()).failures, 1);
      }, skip: skip);

      test('the phone keeps the signing log and spots signatures it did not ask for', () async {
        final (h, record) = await setup();
        final address = record.address;
        expect((await SigningLog.mine(address))!.count, 0);
        final tx1 = _tx();
        final s1 = await sign(h, record, tx1);
        final mine = (await SigningLog.mine(address))!;
        expect(mine.count, 1);
        expect(mine.head, logNext(logGenesis(record.publicKey), 1, keccak256(tx1)));
        expect(s1.log!.sameAs(mine), isTrue);
        expect((await SigningLog.check(address, await h.client.info())).ok, isTrue);

        // Someone signs with the device directly (password and share known).
        final keys = await PasswordKeys.derive(_password, record.salt, record.iterations,
            share: PhoneShare.of(record)!.mac);
        await h.client.sign(
            authKey: keys.authKey, unwrapKey: keys.unwrapKey, transaction: _tx(nonce: 1));
        final c = await SigningLog.check(address, await h.client.info());
        expect(c.kind, LogCheckKind.unknownSignatures);
        expect(c.extra, 1);
        expect(SigningLog.alert.value, isNotNull);
        await SigningLog.accept(address, c.device!);
        expect(SigningLog.alert.value, isNull);

        // Our own request whose reply was lost is recognised as ours.
        final tx3 = _tx(nonce: 2);
        await SigningLog.beforeSign(address, keccak256(tx3));
        await h.client.sign(authKey: keys.authKey, unwrapKey: keys.unwrapKey, transaction: tx3);
        expect((await SigningLog.check(address, await h.client.info())).ok, isTrue);
        expect((await SigningLog.mine(address))!.count, 3);
        keys.dispose();

        // And the normal path keeps working afterwards.
        await sign(h, record, _tx(nonce: 3));
        expect((await SigningLog.mine(address))!.count, 4);
        expect(SigningLog.alert.value, isNull);
      }, skip: skip);

      test('cooling-off is set with the password and the button, and delays new payees',
          () async {
        final (h, record) = await setup(const DeviceOptions(autoButton: true, coolUnitMs: 100));
        final minutes = await WalletService.setCoolingOff(
            client: h.client, record: record, password: _password, minutes: 1);
        expect(minutes, 1);
        expect((await h.client.info()).coolMinutes, 1);
        await expectLater(sign(h, record, _tx()), _deviceError('cooling_off'));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect((await sign(h, record, _tx())).payee, 'new');
        expect((await sign(h, record, _tx(nonce: 1))).payee, 'known');
        // Switching it off waits out the delay first.
        await expectLater(
            WalletService.setCoolingOff(
                client: h.client, record: record, password: _password, minutes: 0),
            _deviceError('cooling_off'));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(
            await WalletService.setCoolingOff(
                client: h.client, record: record, password: _password, minutes: 0),
            0);
      }, skip: skip);

      test('erasing removes the share and the log copy from the phone', () async {
        final (h, record) = await setup();
        await WalletService.wipeEverything(client: h.client, record: record, password: _password);
        expect(await SigningLog.mine(record.address), isNull);
        expect(await WalletService.loadRecord(), isNull);
        await expectLater(PhoneShare.of(record)!.mac(Uint8List(32)),
            throwsA(isA<PhoneShareException>()));
      }, skip: skip);
    });
  }
}
