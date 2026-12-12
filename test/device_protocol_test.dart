// Runs the app's protocol client against the real firmware core (compiled for
// the PC) and against the in-app Dart simulator, with identical expectations.
// Build the firmware simulator first:  firmware\host\build.ps1
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/erc20.dart';
import 'package:cheese_keeper/core/chain/tx_policy.dart';
import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/wallet/device_signer.dart';
import 'package:cheese_keeper/widgets/device_widgets.dart' show screenAddress;
import 'package:flutter_test/flutter_test.dart';
import 'package:web3dart/crypto.dart' as eth;
import 'package:web3dart/web3dart.dart';

import 'support/device_harness.dart';

typedef HarnessFactory = Future<DeviceHarness> Function(DeviceOptions options);

void main() {
  protocolSuite('firmware core (ck_sim)', FirmwareSimHarness.start,
      skip: firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first');
  protocolSuite('Dart simulator', DartSimHarness.start);
  screenSuite(skip: firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first');
}

/// What the device's own OLED shows, from the firmware's renderer (ck_ui.cpp):
/// ck_sim --screen-dir records the text of every frame it would draw.
void screenSuite({String? skip}) {
  group('device screen (ck_sim)', () {
    late Directory dir;
    final harnesses = <DeviceHarness>[];
    setUp(() => dir = Directory.systemTemp.createTempSync('ck_screen'));
    tearDown(() async {
      for (final h in harnesses) {
        await h.close();
      }
      harnesses.clear();
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    Future<DeviceHarness> start({bool autoButton = true}) async {
      final h = await FirmwareSimHarness.start(
          DeviceOptions(autoButton: autoButton, screenDir: dir.path));
      harnesses.add(h);
      return h;
    }

    // Frames are written just after the reply goes out: wait for the text.
    Future<String> screens(String expected) async {
      final file = File('${dir.path}/screens.txt');
      for (var i = 0; i < 100; i++) {
        final s = file.existsSync() ? file.readAsStringSync() : '';
        if (s.contains(expected)) return s;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return file.existsSync() ? file.readAsStringSync() : '';
    }

    // The recipient in the screen's groups of four, over three lines.
    List<String> addressLines(String address) {
      final g = screenAddress(address).split(' ');
      return [
        'to ${g.sublist(0, 4).join(' ')}',
        g.sublist(4, 8).join(' '),
        g.sublist(8).join(' '),
      ];
    }

    final wallet = TestWallet();
    final payee = EthereumAddress.fromHex('0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed');

    test('reports the screen; pairing shows the ID the app shows', () async {
      final h = await start();
      expect((await h.client.info()).display, isTrue);
      final hello = h.client.helloInfo!;
      expect(hello.display, isTrue);
      await wallet.provision(h);
      final s = await screens('PAIRED');
      expect(s, contains('PAIR WITH PHONE?'));
      expect(s, contains(hello.fingerprint));
      expect(s, contains('PAIRED'));
    }, skip: skip);

    Uint8List sepoliaTx(int nonce) => ethTx(
        chainId: 11155111, value: BigInt.from(5) * BigInt.from(10).pow(16), to: payee, nonce: nonce);

    test('first payment to a payee: amount, full address, then a NEW PAYEE page', () async {
      final h = await start(autoButton: false);
      await wallet.provision(h, onButton: (_) => h.pressButton());
      final signed = wallet.sign(h.client, sepoliaTx(7), onButton: (_) {});
      // Stay on the prompt long enough for its second page.
      await Future<void>.delayed(const Duration(milliseconds: 4600));
      await h.pressButton();
      await signed;
      final s = await screens('Signature #1');
      expect(s, contains('NEW PAYEE SEPOLIA'));
      expect(s, isNot(contains('SIGN? SEPOLIA')));
      expect(s, contains('0.05 ETH'));
      for (final line in addressLines(payee.hexEip55)) {
        expect(s, contains(line));
      }
      expect(s, contains('Never paid from'));
      expect(s, contains('1/3'));
      expect(s, contains('2/3'));
      expect(s, contains('SIGNED'));
    }, skip: skip);

    test('known payee: amount and address, then fee and nonce; the log advances', () async {
      final h = await start(autoButton: false);
      await wallet.provision(h, onButton: (_) => h.pressButton());
      await wallet.sign(h.client, sepoliaTx(7), onButton: (_) => h.pressButton());
      final signed = wallet.sign(h.client, sepoliaTx(8), onButton: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 4600));
      await h.pressButton();
      final sig = await signed;
      final s = await screens('Signature #2');
      expect(s, contains('SIGN? SEPOLIA'));
      expect(s, contains('max fee 0.000063 ETH')); // 21000 gas x 3 gwei
      expect(s, contains('nonce 8'));
      expect(s, contains('Plain transfer: no'));
      expect(s, contains('2/2'));
      // The idle screen shows the same log head as the app.
      expect(s, contains('log ${sig.log!.short}'));
    }, skip: skip);

    test('lookalike payee: warning, both addresses, and a long hold to sign', () async {
      final h = await start(autoButton: false);
      await wallet.provision(h, onButton: (_) => h.pressButton());
      await wallet.sign(h.client, sepoliaTx(7), onButton: (_) => h.pressButton());
      // Same first and last characters as the payee, different in between.
      final look = EthereumAddress.fromHex('0x5aae0c51d4f6a4e8b3a7c9e1f2d3b4a5c61beaed');
      final signed = wallet.sign(
          h.client, ethTx(chainId: 11155111, to: look, nonce: 8), onButton: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 4600));
      await h.buttonDown();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      await h.buttonUp();
      expect((await signed).payee, 'lookalike');
      final s = await screens('Signature #2');
      expect(s, contains('LOOKALIKE!'));
      expect(s, contains('NOT the same'));
      expect(s, contains('HOLD 1s'));
      expect(s, contains('new'));
      expect(s, contains('old'));
    }, skip: skip);

    test('cooling-off: the rule change and the wait are shown on the device', () async {
      final h = await FirmwareSimHarness.start(
          DeviceOptions(autoButton: true, screenDir: dir.path, coolUnitMs: 60000));
      harnesses.add(h);
      await wallet.provision(h);
      expect(await h.client.setPolicy(wallet.keys.authKey, 60), 60);
      var s = await screens('CHANGED');
      expect(s, contains('CHANGE RULE?'));
      expect(s, contains('Wait before paying'));
      await expectLater(wallet.sign(h.client, sepoliaTx(7)), deviceError('cooling_off'));
      s = await screens('WAIT');
      expect(s, contains('Cooling-off'));
    }, skip: skip);

    test('known token: symbol and decimals come from the device', () async {
      final h = await start();
      await wallet.provision(h);
      // 1.234567 USDC to bob on Sepolia (the device knows that USDC contract).
      await wallet.sign(h.client, tokenTx(BigInt.from(1234567), chainId: 11155111));
      final s = await screens('SIGNED');
      expect(s, contains('1.234567 USDC'));
      for (final line in addressLines(bob.hexEip55)) {
        expect(s, contains(line));
      }
    }, skip: skip);

    test('refusals and wrong passwords are explained on the device', () async {
      final h = await start();
      await wallet.provision(h);
      await expectLater(
          wallet.sign(h.client, ethTx(data: fromHex('d0e30db0'))), deviceError('unsupported_tx'));
      var s = await screens('REFUSED');
      expect(s, contains('Only plain ETH and'));
      await expectLater(
          TestWallet('wrong horse 2').sign(h.client, ethTx()), deviceError('bad_proof'));
      s = await screens('DENIED');
      expect(s, contains('9 more tries, then it'));
    }, skip: skip);
  });
}

Matcher deviceError(String code) =>
    throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', code));

/// A test wallet: password keys, an Ethereum key pair and this "phone's"
/// pairing key.
class TestWallet {
  TestWallet([String password = 'correct horse 1'])
      : keys = PasswordKeys.deriveSync(password, salt, 1000),
        privateKey = randomBytes(32),
        pairing = p256Generate() {
    publicKey = ethPublicKey(privateKey);
  }
  static final Uint8List salt = randomBytes(16);
  final PasswordKeys keys;
  final Uint8List privateKey;
  final P256KeyPair pairing;
  late final Uint8List publicKey;

  Future<Uint8List> provision(DeviceHarness h,
      {void Function(int)? onButton, String? share}) async {
    final pub = await h.client.provision(
      authKey: keys.authKey,
      unwrapKey: keys.unwrapKey,
      privateKey: Uint8List.fromList(privateKey),
      publicKey: publicKey,
      phonePairingKey: pairing.publicKey,
      share: share,
      onButton: onButton,
    );
    h.pairing = pairing;
    return pub;
  }

  Future<DeviceSignature> sign(CkClient c, Uint8List tx, {void Function(int)? onButton}) =>
      c.sign(authKey: keys.authKey, unwrapKey: keys.unwrapKey, transaction: tx, onButton: onButton);
}

final EthereumAddress bob = EthereumAddress.fromHex('0x00000000000000000000000000000000000b0b00');
final EthereumAddress tokenContract =
    EthereumAddress.fromHex('0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238');

/// An unsigned transaction as the app builds it (the bytes the device gets).
Uint8List ethTx({
  int chainId = 1337,
  BigInt? value,
  int nonce = 0,
  bool eip1559 = true,
  Uint8List? data,
  EthereumAddress? to,
  bool creation = false,
  BigInt? feePerGas,
  int gas = 21000,
}) {
  final fee = EtherAmount.inWei(feePerGas ?? BigInt.from(3000000000));
  return UnsignedTx(
    Transaction(
      to: creation ? null : (to ?? bob),
      value: EtherAmount.inWei(value ?? BigInt.from(10).pow(18)),
      maxGas: gas,
      nonce: nonce,
      data: data ?? Uint8List(0),
      maxFeePerGas: eip1559 ? fee : null,
      maxPriorityFeePerGas: eip1559 ? EtherAmount.inWei(BigInt.from(1000000000)) : null,
      gasPrice: eip1559 ? null : fee,
    ),
    chainId,
  ).payload;
}

Uint8List tokenTx(BigInt amount, {int chainId = 1337, BigInt? value}) => ethTx(
      chainId: chainId,
      to: tokenContract,
      value: value ?? BigInt.zero,
      data: Erc20.transferData(bob.hexEip55, amount),
      gas: 65000,
    );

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
    final tx = ethTx();
    final hash = eth.keccak256(tx);

    test('fresh device: encrypted session, unprovisioned, protocol 4', () async {
      final h = await start();
      expect(h.client.hasSession, isTrue);
      final info = await h.client.info();
      expect(info.provisioned, isFalse);
      expect(info.paired, isFalse);
      expect(info.protocol, 4);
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
      final future = wallet.provision(h, onButton: asked.complete);
      expect(await asked.future.timeout(const Duration(seconds: 5)), 30000,
          reason: 'device must ask for the button first');
      await h.pressButton();
      expect(await future, wallet.publicKey);
      expect((await h.client.info()).provisioned, isTrue);
      await expectLater(other.provision(h), deviceError('already_provisioned'));
    });

    test('pairing rejects a public key that does not belong to the private key', () async {
      final h = await start();
      await expectLater(
        h.client.provision(
          authKey: wallet.keys.authKey,
          unwrapKey: wallet.keys.unwrapKey,
          privateKey: Uint8List.fromList(wallet.privateKey),
          publicKey: other.publicKey,
          phonePairingKey: wallet.pairing.publicKey,
        ),
        deviceError('bad_param'),
      );
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('signs with the wallet key only with the right password and a button press', () async {
      final h = await start();
      await wallet.provision(h);
      await h.client.verify(wallet.keys.authKey);
      var prompts = 0;
      final signed = await wallet.sign(h.client, tx, onButton: (_) => prompts++);
      expect(prompts, 1);
      // The signature (over keccak256 computed by the device) recovers to
      // the wallet's public key.
      final msg = DeviceSigner.recoverable(hash, signed.signature, wallet.publicKey);
      expect(msg.v, anyOf(27, 28));
      await expectLater(other.sign(h.client, tx), deviceError('bad_proof'));
      await expectLater(h.client.verify(other.keys.authKey), deviceError('bad_proof'));
      expect((await h.client.info()).failures, 2);
      await h.client.verify(wallet.keys.authKey);
      expect((await h.client.info()).failures, 0, reason: 'success resets the counter');
    });

    test('a valid proof with the wrong unwrap key cannot sign (needs the password, not just A)',
        () async {
      final h = await start();
      await wallet.provision(h);
      await expectLater(
        h.client.sign(authKey: wallet.keys.authKey, unwrapKey: randomBytes(32), transaction: tx),
        deviceError('bad_proof'),
      );
      expect((await h.client.info()).failures, 1);
    });

    test('the signing proof is bound to the transaction', () async {
      final h = await start();
      await wallet.provision(h);
      final c = await h.client.request({'cmd': 'challenge'});
      final nonce = fromHex(c['nonce'] as String);
      final bigger = ethTx(value: BigInt.from(10).pow(20)); // 100 ETH instead of 1
      final proof = challengeProof(wallet.keys.authKey, labelSign, nonce, hash);
      await expectLater(
        h.client.request({
          'cmd': 'sign',
          'proof': toHex(proof),
          'unwrap': toHex(wallet.keys.unwrapKey),
          'tx': toHex(bigger),
        }),
        deviceError('bad_proof'),
      );
    });

    test('the device decodes what it signs and reports it (ETH, ERC-20, legacy)', () async {
      final h = await start();
      await wallet.provision(h);
      final cases = {
        'ETH (EIP-1559)': ethTx(nonce: 5),
        'ETH (legacy, EIP-155)': ethTx(eip1559: false, chainId: 11155111),
        'ERC-20 transfer': tokenTx(BigInt.from(1234567)),
      };
      for (final MapEntry(key: name, value: t) in cases.entries) {
        final signed = await wallet.sign(h.client, t);
        expect(signed.summary, parseUnsignedTx(t), reason: name);
        DeviceSigner.recoverable(eth.keccak256(t), signed.signature, wallet.publicKey);
      }
      final token = await wallet.sign(h.client, tokenTx(BigInt.from(42)));
      expect(token.summary.token, isTrue);
      expect(token.summary.to, tokenContract.hex);
      expect(token.summary.recipient, bob.hex);
      expect(token.summary.amount, BigInt.from(42));
      final eth1 = await wallet.sign(h.client, tx);
      expect(eth1.summary.token, isFalse);
      expect(eth1.summary.recipient, bob.hex);
      expect(eth1.summary.amount, BigInt.from(10).pow(18));
      expect(eth1.summary.chainId, BigInt.from(1337));
      expect(eth1.summary.maxFee, BigInt.from(21000 * 3000000000));
    });

    test('a long transaction (two keccak blocks, 256-bit values) is hashed right', () async {
      final h = await start(const DeviceOptions());
      await wallet.provision(h, onButton: (_) => h.pressButton());
      final t = UnsignedTx(
        Transaction(
          to: tokenContract,
          value: EtherAmount.zero(),
          maxGas: 1 << 40,
          nonce: 1 << 62,
          data: Erc20.transferData(bob.hexEip55, (BigInt.one << 256) - BigInt.one),
          maxFeePerGas: EtherAmount.inWei(BigInt.one << 200),
          maxPriorityFeePerGas: EtherAmount.inWei(BigInt.one << 199),
        ),
        1 << 40,
      ).payload;
      expect(t.length, greaterThan(136), reason: 'must span two keccak blocks');
      // A fee this size is far above normal: the button has to be held.
      final signed = await wallet.sign(h.client, t, onButton: (_) async {
        await h.buttonDown();
        await Future<void>.delayed(const Duration(milliseconds: 900));
        await h.buttonUp();
      });
      DeviceSigner.recoverable(eth.keccak256(t), signed.signature, wallet.publicKey);
      expect(signed.summary, parseUnsignedTx(t));
    });

    test('refuses to sign anything it cannot read as a plain transfer', () async {
      final h = await start();
      await wallet.provision(h);
      final to = List<int>.filled(19, 0) + [0xb0];
      // legacy without an EIP-155 chain id: replayable on every chain
      final preEip155 = Uint8List.fromList(
          [0xdc, 0x80, 0x01, 0x82, 0x52, 0x08, 0x94, ...to, 0x01, 0x80]);
      // nonce 5 written as 0x81 0x05 instead of 0x05
      final nonCanonical = Uint8List.fromList(
          [0xe0, 0x81, 0x05, 0x01, 0x82, 0x52, 0x08, 0x94, ...to, 0x01, 0x80, 0x01, 0x80, 0x80]);
      final approve = Uint8List.fromList([
        ...fromHex('095ea7b3'),
        ...List.filled(12, 0), ...bob.addressBytes,
        ...List.filled(32, 0xff),
      ]);
      final cases = <String, (Uint8List, String)>{
        'contract call': (ethTx(data: fromHex('d0e30db0')), 'unsupported_tx'),
        'token approval': (ethTx(value: BigInt.zero, data: approve, to: tokenContract), 'unsupported_tx'),
        'token transfer with ETH attached':
            (tokenTx(BigInt.one, value: BigInt.one), 'unsupported_tx'),
        'contract creation': (ethTx(creation: true, data: fromHex('6000')), 'unsupported_tx'),
        'pre-EIP-155 legacy': (preEip155, 'unsupported_tx'),
        'EIP-2930 type 1': (Uint8List.fromList([0x01, 0xc0]), 'unsupported_tx'),
        'trailing bytes': (Uint8List.fromList([...tx, 0x00]), 'bad_tx'),
        'non-canonical integer': (nonCanonical, 'bad_tx'),
        'truncated': (Uint8List.fromList(tx.sublist(0, tx.length - 3)), 'bad_tx'),
      };
      for (final MapEntry(key: name, value: (t, code)) in cases.entries) {
        await expectLater(wallet.sign(h.client, t), deviceError(code), reason: name);
        expect(() => parseUnsignedTx(t), throwsA(isA<TxRejected>().having((e) => e.code, 'code', code)),
            reason: 'app-side policy must agree: $name');
      }
      expect((await h.client.info()).failures, 0, reason: 'a refusal is not a password failure');
    });

    test('only the paired phone can open a session with a provisioned device', () async {
      final h = await start();
      await wallet.provision(h);
      // A stranger without the pairing key: the handshake runs, but no session.
      final stranger = await h.client.hello();
      expect(stranger.paired, isTrue);
      expect(stranger.sessionOpen, isFalse);
      expect(h.client.hasSession, isFalse);
      expect((await h.client.info()).paired, isTrue, reason: 'plain info still answers');
      await expectLater(h.client.verify(other.keys.authKey), deviceError('need_session'));
      // A phone with another pairing key is told so...
      await expectLater(h.client.hello(pairingKey: other.pairing), deviceError('not_paired'));
      // ...and sealed lines under keys it guessed are dropped unread.
      final forged = jsonEncode({'s': 0, 'c': toHex(randomBytes(64))});
      expect((await h.raw(forged))['err'], anyOf('bad_session', 'need_session'));
      expect((await h.client.info()).failures, 0, reason: 'strangers cannot even try passwords');
      // The paired phone gets in.
      final mine = await h.client.hello(pairingKey: wallet.pairing);
      expect(mine.sessionOpen, isTrue);
      await h.client.verify(wallet.keys.authKey);
      final signed = await wallet.sign(h.client, tx);
      DeviceSigner.recoverable(hash, signed.signature, wallet.publicKey);
    });

    test('pairing rejects a phone key that is not a valid P-256 point', () async {
      final h = await start();
      final bad = Uint8List.fromList(wallet.pairing.publicKey)..[64] ^= 1;
      await expectLater(
        h.client.provision(
          authKey: wallet.keys.authKey,
          unwrapKey: wallet.keys.unwrapKey,
          privateKey: Uint8List.fromList(wallet.privateKey),
          publicKey: wallet.publicKey,
          phonePairingKey: bad,
        ),
        deviceError('bad_param'),
      );
    });

    test('a challenge can be used only once', () async {
      final h = await start();
      await wallet.provision(h);
      final c = await h.client.request({'cmd': 'challenge'});
      final proof = toHex(challengeProof(wallet.keys.authKey, labelVerify, fromHex(c['nonce'] as String)));
      expect((await h.client.request({'cmd': 'verify', 'proof': proof}))['ok'], isTrue);
      await expectLater(h.client.request({'cmd': 'verify', 'proof': proof}), deviceError('no_challenge'));
    });

    test('a proof for one action cannot be used for another', () async {
      final h = await start();
      await wallet.provision(h);
      final c = await h.client.request({'cmd': 'challenge'});
      final verifyProof =
          toHex(challengeProof(wallet.keys.authKey, labelVerify, fromHex(c['nonce'] as String)));
      await expectLater(h.client.request({'cmd': 'wipe', 'proof': verifyProof}), deviceError('bad_proof'));
    });

    test('button timeout aborts the signature', () async {
      final h = await start(const DeviceOptions(buttonTimeoutMs: 300));
      final asked = Completer<void>();
      final p = wallet.provision(h, onButton: (_) => asked.complete());
      await asked.future.timeout(const Duration(seconds: 5));
      await h.pressButton();
      await p;
      await expectLater(wallet.sign(h.client, tx), deviceError('button_timeout'));
    });

    test('NO on the touch screen refuses the request at once, and the next one works', () async {
      final h = await start();
      await wallet.provision(h);
      final asked = Completer<void>();
      final refused = expectLater(
          wallet.sign(h.client, tx, onButton: (_) => asked.complete()), deviceError('user_refused'));
      await asked.future.timeout(const Duration(seconds: 5));
      await h.refuse();
      await refused;
      final again = Completer<void>();
      final p = wallet.sign(h.client, tx, onButton: (_) => again.complete());
      await again.future.timeout(const Duration(seconds: 5));
      await h.pressButton();
      expect((await p).signature, isNotEmpty);
    });

    test('other commands are refused while a button press is pending; cancel aborts', () async {
      final h = await start(const DeviceOptions());
      final asked = Completer<void>();
      final p = wallet.provision(h, onButton: (_) => asked.complete());
      await asked.future.timeout(const Duration(seconds: 5));
      await expectLater(h.client.request({'cmd': 'challenge'}), deviceError('busy'));
      final cancelled = expectLater(p, deviceError('cancelled'));
      await h.client.cancel();
      await cancelled;
      expect((await h.client.info()).provisioned, isFalse);
    });

    test('wrong passwords lock the device out, and the counter survives a reboot', () async {
      final h = await start();
      await wallet.provision(h);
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
      await wallet.provision(h);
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
      await wallet.provision(h);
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
      await wallet.provision(h);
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

    group('protocol 4', () {
      // Same first 3 and last 3 hex digits as bob (0x000...0b0b00).
      final bobLookalike = EthereumAddress.fromHex('0x000123456789abcdef0123456789abcdef011b00');
      final carol = EthereumAddress.fromHex('0x7e5f4552091a69125d5dfcb7b8c2659029395bdf');

      test('the lookalike rule matches the firmware', () {
        expect(lookalikeScore(bobLookalike.addressBytes, bob.addressBytes), 6);
        expect(lookalikeScore(bob.addressBytes, bob.addressBytes), 0);
        expect(lookalikeScore(carol.addressBytes, bob.addressBytes), 0);
      });

      test('payee memory: the first payment is new, later ones are known', () async {
        final h = await start();
        await wallet.provision(h);
        final first = await wallet.sign(h.client, tx);
        expect(first.payee, 'new');
        expect(h.client.lastButtonRequest!.payee, 'new');
        final again = await wallet.sign(h.client, ethTx(nonce: 1));
        expect(again.payee, 'known');
        expect(h.client.lastButtonRequest!.payee, 'known');
        // A token transfer to bob pays bob too.
        expect((await wallet.sign(h.client, tokenTx(BigInt.one))).payee, 'known');
        // The list survives a reboot (stored encrypted under the password).
        await h.reboot();
        expect((await wallet.sign(h.client, ethTx(nonce: 2))).payee, 'known');
        expect((await wallet.sign(h.client, ethTx(to: carol))).payee, 'new');
      });

      test('a lookalike payee needs the button held; a short press does nothing', () async {
        final h = await start(const DeviceOptions(holdMs: 600));
        await wallet.provision(h, onButton: (_) => h.pressButton());
        await wallet.sign(h.client, tx, onButton: (_) => h.pressButton());
        final asked = Completer<void>();
        var done = false;
        final signed = wallet.sign(h.client, ethTx(to: bobLookalike, nonce: 1),
            onButton: (_) => asked.complete());
        unawaited(signed.then((_) => done = true, onError: (_) => done = true));
        await asked.future.timeout(const Duration(seconds: 5));
        final req = h.client.lastButtonRequest!;
        expect(req.payee, 'lookalike');
        expect(req.like, bob.hex);
        expect(req.holdMs, 600);
        await h.pressButton();
        await Future<void>.delayed(const Duration(milliseconds: 900));
        expect(done, isFalse, reason: 'a short press must not sign a lookalike');
        await h.buttonDown();
        await Future<void>.delayed(const Duration(milliseconds: 250));
        await h.buttonUp();
        await Future<void>.delayed(const Duration(milliseconds: 700));
        expect(done, isFalse, reason: 'letting go early must not sign');
        await h.buttonDown();
        await Future<void>.delayed(const Duration(milliseconds: 900));
        await h.buttonUp();
        final sig = await signed.timeout(const Duration(seconds: 5));
        expect(sig.payee, 'lookalike');
        DeviceSigner.recoverable(
            eth.keccak256(ethTx(to: bobLookalike, nonce: 1)), sig.signature, wallet.publicKey);
      });

      test('a broken session cancels the waiting request: nothing signed, nothing in clear',
          () async {
        // Found by the firmware fuzzer: the request used to outlive the
        // session, so a later press signed it and sent the reply unencrypted.
        final h = await start(const DeviceOptions());
        await wallet.provision(h, onButton: (_) => h.pressButton());
        final asked = Completer<void>();
        final outcome = wallet
            .sign(h.client, tx, onButton: (_) => asked.complete())
            .then<Object?>((s) => s, onError: (Object e) => e);
        await asked.future.timeout(const Duration(seconds: 5));
        final seen = <String>[];
        final sub = h.transport.lines.listen(seen.add);
        // A sealed frame that does not open ends the session.
        await h.transport.sendLine('{"s":99,"c":"${'00' * 40}"}');
        final err = await outcome.timeout(const Duration(seconds: 5));
        expect(err, isA<CkDeviceException>().having((e) => e.code, 'code', 'bad_session'));
        await h.pressButton();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await sub.cancel();
        expect(seen, hasLength(1), reason: 'only the bad_session notice: $seen');
        expect(seen.single, contains('bad_session'));
        await h.hello();
        expect((await h.client.info()).log!.count, 0, reason: 'nothing was signed');
      });

      test('signing log: a hash chain over every signature, kept across reboots', () async {
        final h = await start();
        await wallet.provision(h);
        var info = await h.client.info();
        var head = logGenesis(wallet.publicKey);
        expect(info.log!.count, 0);
        expect(info.log!.head, head);
        final txs = [tx, ethTx(nonce: 1), tokenTx(BigInt.from(5))];
        for (var i = 0; i < txs.length; i++) {
          final sig = await wallet.sign(h.client, txs[i]);
          head = logNext(head, i + 1, eth.keccak256(txs[i]));
          expect(sig.log!.count, i + 1);
          expect(sig.log!.head, head);
        }
        // Refusals and wrong passwords do not touch the log.
        await expectLater(wallet.sign(h.client, ethTx(data: fromHex('d0e30db0'))),
            deviceError('unsupported_tx'));
        await expectLater(other.sign(h.client, tx), deviceError('bad_proof'));
        await h.reboot();
        info = await h.client.info();
        expect(info.log!.sameAs(SigningLogState(3, head)), isTrue);
      });

      test('the device records whether the password keys include a phone share', () async {
        final h = await start();
        await wallet.provision(h, share: 'hardware');
        final info = await h.client.info();
        expect(info.share, 'hardware');
        expect(info.coolMinutes, 0);
        expect(info.cooling, isEmpty);
        final h2 = await start();
        await wallet.provision(h2);
        expect((await h2.client.info()).share, 'none');
        final h3 = await start();
        await expectLater(
            wallet.provision(h3, share: 'cloud'), deviceError('bad_param'));
      });

      test('cooling-off: a new payee waits; known payees do not', () async {
        final h = await start(const DeviceOptions(autoButton: true, coolUnitMs: 100));
        await wallet.provision(h);
        await wallet.sign(h.client, tx); // bob is known before the rule
        var prompts = 0;
        expect(await h.client.setPolicy(wallet.keys.authKey, 2, onButton: (_) => prompts++), 2);
        expect(prompts, 1, reason: 'changing the rule needs the button');
        expect((await h.client.info()).coolMinutes, 2);
        // Known payee: straight to the button.
        expect((await wallet.sign(h.client, ethTx(nonce: 1))).payee, 'known');
        // New payee: the first request starts the clock.
        final carolTx = ethTx(to: carol, nonce: 2);
        try {
          await wallet.sign(h.client, carolTx);
          fail('a new payee must wait');
        } on CkDeviceException catch (e) {
          expect(e.code, 'cooling_off');
          expect(e.retryMs, inInclusiveRange(1, 200));
          expect(e.payee, 'new');
          expect(e.coolMinutes, 2);
        }
        final waiting = (await h.client.info()).cooling;
        expect(waiting, hasLength(1));
        expect(waiting.single.to, carol.hex);
        // Asking again early does not restart the clock.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await expectLater(wallet.sign(h.client, carolTx), deviceError('cooling_off'));
        await Future<void>.delayed(const Duration(milliseconds: 120));
        final sig = await wallet.sign(h.client, carolTx);
        expect(sig.payee, 'new');
        expect((await h.client.info()).cooling, isEmpty);
        expect((await wallet.sign(h.client, ethTx(to: carol, nonce: 3))).payee, 'known');
        // A lookalike counts as new.
        await expectLater(
            wallet.sign(h.client, ethTx(to: bobLookalike, nonce: 4)), deviceError('cooling_off'));
        expect((await h.client.info()).failures, 0, reason: 'waiting is not a wrong password');
      });

      test('cooling-off: stricter at once, weaker only after the current delay', () async {
        final h = await start(const DeviceOptions(autoButton: true, coolUnitMs: 100));
        await wallet.provision(h);
        expect(await h.client.setPolicy(wallet.keys.authKey, 2), 2);
        expect(await h.client.setPolicy(wallet.keys.authKey, 3), 3, reason: 'stricter: at once');
        try {
          await h.client.setPolicy(wallet.keys.authKey, 0);
          fail('switching it off must wait');
        } on CkDeviceException catch (e) {
          expect(e.code, 'cooling_off');
          expect(e.retryMs, inInclusiveRange(1, 300));
          expect(e.coolMinutes, 3);
        }
        final waiting = (await h.client.info()).cooling;
        expect(waiting.single.coolMinutes, 0);
        expect((await h.client.info()).coolMinutes, 3, reason: 'still in force while waiting');
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(await h.client.setPolicy(wallet.keys.authKey, 0), 0);
        expect((await h.client.info()).coolMinutes, 0);
        // Off: a new payee goes straight to the button.
        expect((await wallet.sign(h.client, ethTx(to: carol))).payee, 'new');
        // The proof is bound to the number of minutes.
        final c = await h.client.request({'cmd': 'challenge'});
        final proof = policyProof(wallet.keys.authKey, fromHex(c['nonce'] as String), 60);
        await expectLater(
            h.client.request({'cmd': 'policy', 'proof': toHex(proof), 'coolMin': 1}),
            deviceError('bad_proof'));
        await expectLater(h.client.setPolicy(wallet.keys.authKey, 100000), deviceError('bad_param'));
      });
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
        expect(openReply(s, r)['proto'], 4);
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
