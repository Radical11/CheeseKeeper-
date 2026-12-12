// A wallet created on the CheeseKeeper itself (firmware 4.2): the device
// makes the recovery phrase, shows it only on its screen, quizzes the user
// and stores the key; the phone sees no word of it. Runs against the real
// firmware core (ck_sim, which prints its screen on request) and the in-app
// simulator. The tests read the words off the "screen" the way a person
// would, then answer the quiz with the letter only.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/crypto/phone_share.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/services/wallet_service.dart';
import 'package:cheese_keeper/core/wallet/device_signer.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/crypto.dart' as eth;
import 'package:web3dart/web3dart.dart';

import 'support/device_harness.dart';

const _password = 'correct horse 1';

Matcher _deviceError(String code) =>
    throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', code));

Uint8List _tx({int nonce = 0}) => UnsignedTx(
      Transaction(
        to: EthereumAddress.fromHex('0x00000000000000000000000000000000000b0b00'),
        value: EtherAmount.inWei(BigInt.from(10).pow(15)),
        maxGas: 21000,
        nonce: nonce,
        maxFeePerGas: EtherAmount.inWei(BigInt.from(3000000000)),
        maxPriorityFeePerGas: EtherAmount.inWei(BigInt.from(1000000000)),
      ),
      1337,
    ).payload;

/// A link that can be cut on demand (the requests fail as if the phone had
/// walked out of Bluetooth range) and mended again.
class _CuttableLink implements CkTransport {
  _CuttableLink(this.inner);
  final CkTransport inner;
  bool cut = false;

  @override
  Stream<String> get lines => inner.lines;
  @override
  Future<void> sendLine(String line) =>
      cut ? Future.error(CkDeviceException('disconnected')) : inner.sendLine(line);
  @override
  Future<void> get done => inner.done;
  @override
  bool get isConnected => !cut && inner.isConnected;
  @override
  String get name => inner.name;
  @override
  String get id => inner.id;
  @override
  Future<void> close() async {}
}

/// What a person reads on the device: the phrase pages and the quiz.
class Screen {
  Screen(this.lines);
  final List<String> lines;

  String get text => lines.join(' | ');

  /// Words shown on a phrase page, by number (1-based).
  Map<int, String> get words {
    final out = <int, String>{};
    if (!lines.any((l) => RegExp(r'^WORDS \d+-\d+/12\b').hasMatch(l))) return out;
    for (var i = 0; i + 1 < lines.length; i++) {
      final n = RegExp(r'^\s*(\d+)$').firstMatch(lines[i]);
      if (n != null && RegExp(r'^[a-z]+$').hasMatch(lines[i + 1])) {
        out[int.parse(n.group(1)!)] = lines[i + 1];
      }
    }
    return out;
  }

  /// The quiz: which word is asked for (1-based) and the A/B/C candidates.
  (int, List<String>)? get question {
    int? pos;
    final choices = <String>[];
    for (final l in lines) {
      final q = RegExp(r'^WORD #(\d+) \?').firstMatch(l);
      if (q != null) pos = int.parse(q.group(1)!);
      final c = RegExp(r'^([A-C]) ([a-z]+)$').firstMatch(l);
      if (c != null) choices.add(c.group(2)!);
    }
    return pos == null ? null : (pos, choices);
  }
}

class Setup {
  Setup() : keys = PasswordKeys.deriveSync(_password, salt, 1000), pairing = p256Generate();
  static final Uint8List salt = randomBytes(16);
  final PasswordKeys keys;
  final P256KeyPair pairing;

  Future<GenerateStart> generate(DeviceHarness h) => h.client.generate(
        authKey: keys.authKey,
        unwrapKey: keys.unwrapKey,
        phonePairingKey: pairing.publicKey,
        entropy: randomBytes(32),
      );
}

Future<Screen> screenOf(DeviceHarness h) async => Screen(await h.screen());

/// Pages through the phrase with BOOT, writing the words down; leaves the
/// device on the quiz.
Future<List<String>> readPhrase(DeviceHarness h) async {
  final words = <int, String>{};
  for (var page = 0; page < 4; page++) {
    final s = await screenOf(h);
    expect(s.words.length, 3, reason: s.text);
    words.addAll(s.words);
    await h.pressButton();
  }
  expect(words.keys.toList()..sort(), List.generate(12, (i) => i + 1));
  return [for (var i = 1; i <= 12; i++) words[i]!];
}

/// The letter of the right candidate for the question on screen.
Future<int> rightPick(DeviceHarness h, List<String> phrase) async {
  final s = await screenOf(h);
  final q = s.question;
  expect(q, isNotNull, reason: s.text);
  final (pos, choices) = q!;
  expect(choices.length, 3);
  final pick = choices.indexOf(phrase[pos - 1]);
  expect(pick, isNot(-1), reason: 'the right word is among the candidates: ${s.text}');
  return pick;
}

final _radioKey = randomBytes(32);

void main() {
  derivationSuite();
  final suites = <(String, Future<DeviceHarness> Function(DeviceOptions), String?)>[
    (
      'firmware core (ck_sim)',
      FirmwareSimHarness.start,
      firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first'
    ),
    ('Dart simulator', DartSimHarness.start, null),
  ];
  for (final (name, create, skip) in suites) {
    seedSuite(name, create, skip: skip);
  }
}

/// The firmware's own BIP-39 / BIP-32 code (ck_hd.cpp) against the app's.
void derivationSuite() {
  final skip = firmwareSimAvailable ? null : 'build firmware/host/build.ps1 first';
  test('firmware BIP-39/BIP-32 matches the app (21 phrases)', () async {
    final entropies = [Uint8List(16), for (var i = 0; i < 20; i++) randomBytes(16)];
    for (final e in entropies) {
      final r = await Process.run(firmwareSimPath, ['--derive', toHex(e)]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final j = jsonDecode((r.stdout as String).trim()) as Map<String, dynamic>;
      final mnemonic = bip39.entropyToMnemonic(toHex(e));
      expect(j['words'], mnemonic);
      expect(j['valid'], isTrue);
      expect(j['selftest'], isTrue);
      expect(j['seed'], bip39.mnemonicToSeedHex(mnemonic));
      final priv = HdWallet.privateKeyFromMnemonic(mnemonic);
      expect(j['priv'], toHex(priv));
      expect(j['pub'], toHex(ethPublicKey(priv)));
      final account = HdWallet.accountKeyFromMnemonic(mnemonic);
      expect(j['acct'], toHex(account.publicKey));
      expect(j['cc'], toHex(account.chainCode));
      expect(j['pfp'], account.parentFingerprint);
      expect(j['mfp'], account.masterFingerprint);
    }
    // The BIP-39 test vector everybody knows.
    expect(
        bip39.entropyToMnemonic(toHex(Uint8List(16))),
        'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
        'abandon about');
  }, skip: skip);
}

void seedSuite(String name, Future<DeviceHarness> Function(DeviceOptions) create, {String? skip}) {
  group('$name: wallet created on the device', () {
    final harnesses = <DeviceHarness>[];
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      PhoneShare.forceSoftware = true;
    });
    tearDown(() async {
      for (final h in harnesses) {
        await h.close();
      }
      harnesses.clear();
    });

    Future<DeviceHarness> start({bool display = true, int setupTimeoutMs = 600000}) async {
      final h = await create(DeviceOptions(display: display, setupTimeoutMs: setupTimeoutMs));
      harnesses.add(h);
      return h;
    }

    test('phrase on screen, quiz, finish: the device signs with that phrase', () async {
      final h = await start();
      expect(h.client.helloInfo!.seedGen, isTrue);
      final s = Setup();
      final g = await s.generate(h);
      expect((g.words, g.pages, g.checks, g.choices), (12, 4, 3, 3));
      expect((await h.client.info()).setupStage, 'words');

      final phrase = await readPhrase(h);
      expect(HdWallet.isValidMnemonic(phrase.join(' ')), isTrue);
      expect((await h.client.info()).setupStage, 'check');

      expect(await h.client.confirmWord(1, await rightPick(h, phrase)), isFalse);
      expect(await h.client.confirmWord(2, await rightPick(h, phrase)), isFalse);
      expect(await h.client.confirmWord(3, await rightPick(h, phrase)), isTrue);
      expect((await h.client.info()).setupStage, 'checked');
      expect((await screenOf(h)).text, contains('BACKUP CHECKED'));
      // Asking again changes nothing.
      expect(await h.client.confirmWord(3, 0), isTrue);

      final wallet = await h.client.finishGenerate(onButton: (_) => h.pressButton());
      h.pairing = s.pairing;
      final priv = HdWallet.privateKeyFromMnemonic(phrase.join(' '));
      expect(wallet.publicKey, ethPublicKey(priv));
      final account = HdWallet.accountKeyFromMnemonic(phrase.join(' '));
      expect(wallet.account.publicKey, account.publicKey);
      expect(wallet.account.chainCode, account.chainCode);
      expect(wallet.account.masterFingerprint, account.masterFingerprint);
      expect(WalletService.accountMatches(wallet.account, wallet.publicKey), isTrue);

      final info = await h.client.info();
      expect(info.provisioned, isTrue);
      expect(info.seedOrigin, 'device');
      expect(info.setupStage, isNull);
      expect((await screenOf(h)).words, isEmpty);

      // It signs with the key of that phrase, after a reconnect too.
      await h.reboot();
      final tx = _tx();
      final signed = await h.client.sign(
          authKey: s.keys.authKey,
          unwrapKey: s.keys.unwrapKey,
          transaction: tx,
          onButton: (_) => h.pressButton());
      final hash = eth.keccak256(tx);
      final sig = signed.signature;
      final r = eth.bytesToUnsignedInt(sig.sublist(0, 32)), sv = eth.bytesToUnsignedInt(sig.sublist(32));
      final matches = [27, 28].any((v) {
        try {
          return toHex(eth.ecRecover(hash, eth.MsgSignature(r, sv, v))) ==
              toHex(ethPublicKey(priv).sublist(1));
        } catch (_) {
          return false;
        }
      });
      expect(matches, isTrue);
      await expectLater(s.generate(h), _deviceError('already_provisioned'));
    }, skip: skip);

    test('a wrong word sends the user back to the phrase', () async {
      final h = await start();
      final s = Setup();
      await s.generate(h);
      final phrase = await readPhrase(h);
      final right = await rightPick(h, phrase);
      final asked = (await screenOf(h)).question!.$1;
      await expectLater(h.client.confirmWord(1, (right + 1) % 3), _deviceError('wrong_word'));
      expect((await screenOf(h)).text, contains('WRONG'));
      expect((await h.client.info()).setupStage, 'words');
      // The first press only clears the message: words 1-3 are next.
      await h.pressButton();
      expect((await screenOf(h)).words.keys, [1, 2, 3]);
      // The quiz cannot be answered from the phrase pages.
      await expectLater(h.client.confirmWord(1, 0), _deviceError('not_shown'));
      for (var i = 0; i < 4; i++) {
        await h.pressButton();
      }
      // The quiz starts over: question 1 again, and the right one passes.
      expect((await screenOf(h)).question, isNotNull);
      expect(asked, inInclusiveRange(1, 12));
      expect(await h.client.confirmWord(1, await rightPick(h, phrase)), isFalse);
      // A wrong answer later in the quiz also starts it over from question 1.
      await expectLater(h.client.confirmWord(2, (await rightPick(h, phrase) + 1) % 3), _deviceError('wrong_word'));
      await expectLater(h.client.confirmWord(2, 0), _deviceError('stale'));
      // From the quiz BOOT goes back to the words.
      for (var i = 0; i < 5; i++) {
        await h.pressButton();
      }
      expect((await screenOf(h)).question, isNotNull);
      await h.pressButton();
      expect((await screenOf(h)).words.keys, [1, 2, 3]);
    }, skip: skip);

    test('guessing does not pass the quiz: three wrong answers throw the words away', () async {
      final h = await start();
      final s = Setup();
      await s.generate(h);
      final phrase = await readPhrase(h);
      for (var strike = 1; strike <= 3; strike++) {
        final wrong = (await rightPick(h, phrase) + 1) % 3;
        if (strike < 3) {
          await expectLater(h.client.confirmWord(1, wrong), _deviceError('wrong_word'));
          await h.pressButton(); // clears WRONG
          for (var i = 0; i < 4; i++) {
            await h.pressButton();
          }
        } else {
          await expectLater(h.client.confirmWord(1, wrong), _deviceError('backup_failed'));
        }
      }
      expect((await screenOf(h)).text, contains('WORDS GONE'));
      expect((await screenOf(h)).words, isEmpty);
      expect((await h.client.info()).setupStage, isNull);
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      await expectLater(h.client.finishGenerate(onButton: (_) => h.pressButton()), _deviceError('no_setup'));
      expect((await h.client.info()).provisioned, isFalse);
      // A new attempt gets new words.
      await s.generate(h);
      expect(await readPhrase(h), isNot(phrase));
    }, skip: skip);

    test('order of steps is enforced', () async {
      final h = await start();
      final s = Setup();
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      await expectLater(h.client.finishGenerate(), _deviceError('no_setup'));
      await s.generate(h);
      await expectLater(h.client.confirmWord(1, 0), _deviceError('not_shown'));
      await expectLater(h.client.confirmWord(2, 0), _deviceError('stale'));
      await expectLater(h.client.finishGenerate(), _deviceError('not_checked'));
      // No phone-made key can slip in while the device is making one.
      final other = randomBytes(32);
      await expectLater(
          h.client.provision(
            authKey: s.keys.authKey,
            unwrapKey: s.keys.unwrapKey,
            privateKey: other,
            publicKey: ethPublicKey(other),
            phonePairingKey: s.pairing.publicKey,
          ),
          _deviceError('busy'));
      await readPhrase(h);
      await expectLater(h.client.confirmWord(1, 3), _deviceError('bad_param'));
      // Cancel drops the phrase.
      await h.client.cancel();
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      expect((await h.client.info()).provisioned, isFalse);
    }, skip: skip);

    test('a new session or a long pause drops the phrase', () async {
      final h = await start(setupTimeoutMs: 400);
      final s = Setup();
      await s.generate(h);
      await h.hello(); // e.g. the app reconnected
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      expect((await screenOf(h)).words, isEmpty);

      await s.generate(h);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      expect((await screenOf(h)).text, contains('TIMED OUT'));
    }, skip: skip);

    test('the touch screen: the quiz is answered on the device, swipes turn pages', () async {
      final h = await start();
      final s = Setup();
      await s.generate(h);
      // Swipe back from words 4-6 to 1-3.
      await h.pressButton();
      expect((await screenOf(h)).words.keys, [4, 5, 6]);
      await h.swipeBack();
      expect((await screenOf(h)).words.keys, [1, 2, 3]);
      await h.swipeBack(); // nothing before the first page
      expect((await screenOf(h)).words.keys, [1, 2, 3]);
      final phrase = await readPhrase(h);
      // A wrong tap: back to the words, the quiz starts over.
      await h.tapChoice((await rightPick(h, phrase) + 1) % 3);
      expect((await screenOf(h)).text, contains('WRONG'));
      expect((await h.client.info()).setupStage, 'words');
      await h.pressButton();
      for (var i = 0; i < 4; i++) {
        await h.pressButton();
      }
      for (var q = 0; q < 3; q++) {
        await h.tapChoice(await rightPick(h, phrase));
      }
      expect((await h.client.info()).setupStage, 'checked');
      expect((await screenOf(h)).text, contains('BACKUP CHECKED'));
      // Taps are ignored once it is checked; the phone stores the wallet.
      await h.tapChoice(0);
      final wallet = await h.client.finishGenerate(onButton: (_) => h.pressButton());
      expect(wallet.publicKey, ethPublicKey(HdWallet.privateKeyFromMnemonic(phrase.join(' '))));
    }, skip: skip);

    test('pairing works over the USB cable only, never over the radio', () async {
      final h = await start();
      await h.setWired(false);
      await h.hello();
      final s = Setup();
      await expectLater(s.generate(h), _deviceError('cable_only'));
      expect((await screenOf(h)).words, isEmpty);
      await expectLater(
          h.client.provision(
            authKey: s.keys.authKey,
            unwrapKey: s.keys.unwrapKey,
            privateKey: _radioKey,
            publicKey: ethPublicKey(_radioKey),
            phonePairingKey: s.pairing.publicKey,
            onButton: (_) => h.pressButton(),
          ),
          _deviceError('cable_only'));
      expect((await h.client.info()).provisioned, isFalse);

      // A setup started on the cable ends when the phone moves to the radio.
      await h.setWired(true);
      await h.hello();
      await s.generate(h);
      final phrase = await readPhrase(h);
      await h.setWired(false);
      await h.hello();
      expect(phrase, hasLength(12));
      await expectLater(h.client.confirmWord(1, 0), _deviceError('no_setup'));
      await expectLater(h.client.finishGenerate(onButton: (_) => h.pressButton()), _deviceError('no_setup'));
      expect((await h.client.info()).provisioned, isFalse);
    }, skip: skip);

    test('a device without a screen cannot create the wallet', () async {
      final h = await start(display: false);
      expect(h.client.helloInfo!.seedGen, isFalse);
      await expectLater(Setup().generate(h), _deviceError('no_display'));
    }, skip: skip);

    test('a wallet made on the phone reports its origin', () async {
      final h = await start();
      final s = Setup();
      final key = randomBytes(32);
      await h.client.provision(
        authKey: s.keys.authKey,
        unwrapKey: s.keys.unwrapKey,
        privateKey: key,
        publicKey: ethPublicKey(key),
        phonePairingKey: s.pairing.publicKey,
        onButton: (_) => h.pressButton(),
      );
      expect((await h.client.info()).seedOrigin, 'phone');
    }, skip: skip);

    test('WalletService: create on the device, then log in and sign', () async {
      final h = await start();
      final setup = await WalletService.startDeviceWallet(
          client: h.client, password: _password, iterations: 1000);
      final phrase = await readPhrase(h);
      expect(await setup.answer(await rightPick(h, phrase)), isFalse);
      expect(setup.question, 2);
      // A wrong answer starts the questions over, on the phone too.
      await expectLater(setup.answer((await rightPick(h, phrase) + 1) % 3), _deviceError('wrong_word'));
      expect(setup.question, 1);
      await h.pressButton();
      for (var i = 0; i < 4; i++) {
        await h.pressButton();
      }
      expect(await setup.answer(await rightPick(h, phrase)), isFalse);
      expect(await setup.answer(await rightPick(h, phrase)), isFalse);
      expect(setup.question, 3);
      expect(await setup.answer(await rightPick(h, phrase)), isTrue);
      expect(setup.checked, isTrue);
      final record = await setup.finish(deviceId: 'test', onButton: (_) => h.pressButton());
      h.pairing = record.pairingKey;
      expect(record.seedOnDevice, isTrue);
      expect(record.hasMnemonic, isTrue);
      expect(record.account, isNotNull);
      expect(record.address, HdWallet.addressOf(HdWallet.privateKeyFromMnemonic(phrase.join(' '))));
      final loaded = await WalletService.loadRecord();
      expect(loaded!.seedOnDevice, isTrue);

      await WalletService.login(client: h.client, record: record, password: _password);
      final signed = await WalletService.signTransaction(
          client: h.client,
          record: record,
          password: _password,
          transaction: _tx(),
          onButton: (_) => h.pressButton());
      expect(signed.signature.length, 64);
    }, skip: skip);

    test('WalletService: the link drops right after the device stores: the phone keeps the wallet',
        () async {
      final h = await start();
      // A client of our own on a link the test can cut.
      final link = _CuttableLink(h.transport);
      final client = CkClient(link);
      await client.hello();
      final setup = await WalletService.startDeviceWallet(
          client: client, password: _password, iterations: 1000);
      final phrase = await readPhrase(h);
      for (var i = 0; i < 3; i++) {
        await setup.answer(await rightPick(h, phrase));
      }
      // The device has stored the wallet and answered; the link goes before
      // the phone's own check.
      final record = await setup.finish(
        deviceId: 'test',
        onButton: (_) => h.pressButton(),
        onProgress: (step) {
          if (step.startsWith('Verifying')) link.cut = true;
        },
      );
      expect(setup.stored, isTrue);
      expect(record.address, HdWallet.addressOf(HdWallet.privateKeyFromMnemonic(phrase.join(' '))));
      expect((await WalletService.loadRecord())?.address, record.address);
      // Back in range: the saved record opens the wallet.
      link.cut = false;
      await client.hello(pairingKey: record.pairingKey);
      await WalletService.login(client: client, record: record, password: _password);
    }, skip: skip);
  });
}
