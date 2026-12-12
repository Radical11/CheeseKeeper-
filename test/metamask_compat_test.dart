// End to end against MetaMask's own QR hardware-wallet code
// (@metamask/eth-qr-keyring, run by tool/metamask_compat/keyring.mjs):
//
//   1. MetaMask scans the app's account QR code and lists the addresses;
//      account 1 must be the CheeseKeeper's address.
//   2. MetaMask asks for signatures (EIP-1559 and legacy ETH, a USDC
//      transfer, an approve() and a message) as animated QR codes. The app
//      scans them (missing frames on purpose), checks them, has the device
//      sign (firmware core and Dart simulator) and answers with its QR code.
//   3. MetaMask turns each answer into a signed transaction; it must be
//      valid, from the wallet's address, with the hash the app predicted.
//      approve() and the message must be refused.
//
// Needs Node.js and `npm install` in tool/metamask_compat; skipped otherwise.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cheese_keeper/core/crypto/phone_share.dart';
import 'package:cheese_keeper/core/qr/eth_qr.dart';
import 'package:cheese_keeper/core/qr/ur.dart';
import 'package:cheese_keeper/core/services/metamask_service.dart';
import 'package:cheese_keeper/core/services/wallet_service.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/device_harness.dart';

const _mnemonic = 'test test test test test test test test test test test junk';
const _password = 'correct horse 1';

bool get _nodeReady {
  if (!Directory('tool/metamask_compat/node_modules/@metamask/eth-qr-keyring').existsSync()) return false;
  try {
    return Process.runSync('node', ['--version'], runInShell: true).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  final skip = _nodeReady ? null : 'needs Node.js and `npm install` in tool/metamask_compat';
  final suites = <(String, Future<DeviceHarness> Function(DeviceOptions), String?)>[
    ('firmware core (ck_sim)', FirmwareSimHarness.start, firmwareSimAvailable ? skip : 'build firmware/host/build.ps1 first'),
    ('Dart simulator', DartSimHarness.start, skip),
  ];

  for (final (name, create, skipReason) in suites) {
    test('MetaMask keyring <-> CheeseKeeper over QR codes ($name)', () async {
      SharedPreferences.setMockInitialValues({});
      PhoneShare.forceSoftware = true;
      final h = await create(const DeviceOptions(autoButton: true));
      addTearDown(h.close);
      final record = await WalletService.createWallet(
        client: h.client,
        password: _password,
        privateKey: HdWallet.privateKeyFromMnemonic(_mnemonic),
        hasMnemonic: true,
        account: HdWallet.accountKeyFromMnemonic(_mnemonic),
        deviceId: 'test',
        iterations: 1000,
      );
      h.pairing = record.pairingKey;

      final node = await Process.start('node', ['tool/metamask_compat/keyring.mjs'], runInShell: true);
      addTearDown(node.kill);
      final out = node.stdout.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();
      final stderr = StringBuffer();
      node.stderr.transform(utf8.decoder).listen(stderr.write);
      final lines = StreamIterator(out);
      Future<Map<String, dynamic>> next() async {
        if (!await lines.moveNext().timeout(const Duration(seconds: 60))) {
          fail('keyring.mjs ended: $stderr');
        }
        final m = jsonDecode(lines.current) as Map<String, dynamic>;
        if (m['fatal'] != null) fail('keyring.mjs: ${m['fatal']}');
        return m;
      }

      void send(Map<String, dynamic> m) => node.stdin.writeln(jsonEncode(m));

      // 1. Pairing.
      send({'pair': MetaMaskService.accountQr(record)});
      final paired = await next();
      expect((paired['accounts'] as List).single.toString().toLowerCase(), record.address.toLowerCase());
      expect(paired['name'], 'CheeseKeeper');

      // 2. + 3. Signing.
      final predicted = <String, String>{};
      final results = <String, Map<String, dynamic>>{};
      while (true) {
        final m = await next();
        if (m['done'] == true) break;
        if (m['result'] != null) {
          final r = m['result'] as Map<String, dynamic>;
          results[r['label'] as String] = r;
          continue;
        }
        final sign = m['sign'] as Map<String, dynamic>;
        final label = sign['label'] as String;
        final parts = (sign['parts'] as List).cast<String>();
        final count = sign['fragments'] as int;
        // A real camera misses frames: drop every other plain frame.
        final decoder = URDecoder();
        for (var i = 0; i < parts.length && !decoder.isComplete; i++) {
          if (count > 1 && i < count && i.isEven) continue;
          decoder.receive(parts[i]);
        }
        expect(decoder.isComplete, isTrue, reason: '$label: animated QR did not complete');
        final request = EthSignRequest.fromUR(decoder.result!);
        expect(request.requestIdText, sign['requestId']);
        try {
          final signed = await MetaMaskService.sign(
            client: h.client,
            record: record,
            password: _password,
            request: request,
          );
          predicted[label] = signed.txHash;
          send({'ur': signed.ur});
        } on MetaMaskRefusal catch (e) {
          send({'refused': e.code});
        }
      }

      for (final label in ['eip1559-eth', 'legacy-eth', 'eip1559-usdc']) {
        final r = results[label]!;
        expect(r['ok'], isTrue, reason: '$label: ${r['error']}');
        expect(r['valid'], isTrue, reason: label);
        expect((r['sender'] as String).toLowerCase(), record.address.toLowerCase(), reason: label);
        expect(r['hash'], predicted[label], reason: '$label: the app predicts the broadcast hash');
      }
      expect(results['eip1559-approve']!['ok'], isFalse);
      expect(results['eip1559-approve']!['error'], contains('unsupported_tx'));
      expect(results['personal-message']!['ok'], isFalse);
      expect(results['personal-message']!['error'], contains('unsupported_message'));
      expect(await node.exitCode.timeout(const Duration(seconds: 20)), 0);
    }, skip: skipReason, timeout: const Timeout(Duration(minutes: 3)));
  }
}
