// Client side of the CheeseKeeper device protocol (version 4): newline-
// delimited JSON, independent of how bytes travel (BLE, the in-app
// simulator, or the PC build of the firmware used by the tests).
// See docs/PROTOCOL.md.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:web3dart/crypto.dart' show keccak256;

import '../chain/tx_policy.dart';
import '../crypto/ck_crypto.dart';
import '../qr/eth_qr.dart';

/// Protocol version this app speaks.
const int ckProtocolVersion = 4;

/// A bidirectional line-oriented link to a CheeseKeeper.
abstract class CkTransport {
  /// Complete response lines from the device (without the newline).
  Stream<String> get lines;

  /// Sends one request line; the transport adds the newline/framing.
  Future<void> sendLine(String line);

  /// Completes when the link drops.
  Future<void> get done;

  bool get isConnected;

  /// Human-readable name, e.g. "CheeseKeeper-1A2B".
  String get name;

  /// Stable identifier used to reconnect to the same device.
  String get id;

  Future<void> close();
}

class DeviceInfo {
  DeviceInfo.fromJson(Map<String, dynamic> j)
      : firmware = j['fw'] as String? ?? '?',
        protocol = j['proto'] as int? ?? 0,
        provisioned = j['provisioned'] as bool? ?? false,
        paired = j['paired'] as bool? ?? false,
        failures = j['failures'] as int? ?? 0,
        maxFailures = j['maxFailures'] as int? ?? 0,
        lockedMs = j['lockedMs'] as int? ?? 0,
        requiresButton = j['button'] as bool? ?? true,
        session = j['session'] as bool? ?? false,
        display = j['display'] as bool? ?? false,
        touch = j['touch'] as bool? ?? false,
        seedGen = j['seedgen'] as bool? ?? false,
        seedOrigin = j['seed'] as String?,
        setupStage = j['setup'] as String?,
        coolMinutes = j['coolMin'] as int?,
        share = j['share'] as String?,
        log = j['log'] is Map<String, dynamic> ? SigningLogState.fromJson(j['log']) : null,
        cooling = [
          for (final e in (j['cooling'] as List<dynamic>? ?? const []))
            if (e is Map<String, dynamic>) CoolingRequest.fromJson(e)
        ];

  final String firmware;
  final int protocol;
  final bool provisioned;

  /// Paired with a phone key: only that phone can open a session.
  final bool paired;
  final int failures;
  final int maxFailures;
  final int lockedMs;
  final bool requiresButton;
  final bool session;

  /// The device has its own screen (OLED): it shows each request there.
  final bool display;

  /// Its screen is a touch screen with NO / OK buttons (firmware 4.3+).
  final bool touch;

  /// The device can create a wallet itself (firmware 4.2+ with a screen).
  final bool seedGen;

  /// A wallet being created on the device: 'words' (phrase on screen),
  /// 'check' (quiz) or 'checked'. Null otherwise.
  final String? setupStage;

  // Only reported inside the encrypted session, for a provisioned device:

  /// Where the recovery phrase was made: 'device' or 'phone'.
  final String? seedOrigin;

  /// Cooling-off for first payments to new payees, in minutes (0 = off).
  final int? coolMinutes;

  /// Whether the wallet's password keys include a phone-held secret:
  /// 'hardware', 'software' or 'none'.
  final String? share;

  /// The device's signing log.
  final SigningLogState? log;

  /// Requests waiting out the cooling-off delay.
  final List<CoolingRequest> cooling;
}

/// Signatures made since setup, and the hash chain over them.
class SigningLogState {
  SigningLogState(this.count, this.head);
  SigningLogState.fromJson(Map<String, dynamic> j)
      : count = j['n'] as int? ?? 0,
        head = fromHex(j['head'] as String? ?? '');
  final int count;
  final Uint8List head;

  String get short => head.length >= 4 ? logShort(head) : '?';

  bool sameAs(SigningLogState o) => count == o.count && constantTimeEquals(head, o.head);

  Map<String, dynamic> toJson() => {'n': count, 'head': toHex(head)};
}

/// A payment (or a policy change) waiting out the cooling-off delay.
class CoolingRequest {
  CoolingRequest.fromJson(Map<String, dynamic> j)
      : to = j['to'] as String?,
        coolMinutes = j['coolMin'] as int?,
        readyMs = j['readyMs'] as int? ?? 0;

  /// Recipient (lower-case hex), or null for a policy change.
  final String? to;

  /// The weaker policy waiting to be confirmed.
  final int? coolMinutes;

  /// Until the request may be sent again (0: now).
  final int readyMs;
}

/// What the device said when it started waiting for its button.
class ButtonRequest {
  ButtonRequest.fromJson(Map<String, dynamic> j)
      : timeoutMs = j['timeoutMs'] as int? ?? 30000,
        payee = j['payee'] as String?,
        like = j['like'] as String?,
        feeHigh = j['feeHigh'] as bool? ?? false,
        holdMs = j['holdMs'] as int? ?? 0;
  final int timeoutMs;

  /// For a payment: the network fee is above 0.01 ETH (the device asks for
  /// a hold, firmware 4.3+).
  final bool feeHigh;

  /// For a payment: 'known', 'new' or 'lookalike' (the device's own payee list).
  final String? payee;

  /// For a lookalike: the address paid before that it imitates.
  final String? like;

  /// How long the button must be held (lookalike or high fee; 0: a press).
  final int holdMs;
}

/// Result of the session handshake.
class HelloInfo {
  HelloInfo(this.firmware, this.protocol, this.provisioned, this.identity,
      {this.paired = false,
      this.sessionOpen = true,
      this.display = false,
      this.touch = false,
      this.seedGen = false});
  final String firmware;
  final int protocol;
  final bool provisioned;

  /// The device is paired with a phone key.
  final bool paired;

  /// False when the device is paired and we did not present its pairing key:
  /// only plaintext `info` works then.
  final bool sessionOpen;

  /// The device's long-term P-256 identity key (pinned at pairing).
  final Uint8List identity;

  /// The device has its own screen (OLED).
  final bool display;

  /// Its screen has touch buttons (NO / OK) as well as BOOT.
  final bool touch;

  /// The device can create the wallet itself: the recovery phrase is made
  /// and shown only on the device (firmware 4.2+ with a screen).
  final bool seedGen;

  String get fingerprint => identityFingerprint(identity);
}

class CkDeviceException implements Exception {
  CkDeviceException(this.code,
      {this.retryMs = 0, this.failures, this.maxFailures, this.payee, this.coolMinutes});

  final String code;
  final int retryMs;
  final int? failures;
  final int? maxFailures;

  /// cooling_off: the payee's status ('new' or 'lookalike'; null for a
  /// policy change) and the policy in force.
  final String? payee;
  final int? coolMinutes;

  static String _duration(int ms) {
    final s = (ms / 1000).ceil();
    if (s < 90) return '$s s';
    final m = (s / 60).ceil();
    return m < 90 ? '$m min' : '${(m / 60).ceil()} h';
  }

  String get message {
    switch (code) {
      case 'bad_proof':
        final left = (maxFailures != null && failures != null) ? maxFailures! - failures! : null;
        final wait = retryMs > 0 ? ' Wait ${_duration(retryMs)} before the next try.' : '';
        return 'Wrong password.${left != null ? ' $left attempts left before the device erases itself.' : ''}$wait';
      case 'locked':
        return 'Too many wrong passwords. Try again in ${_duration(retryMs)}.';
      case 'wiped':
        return 'Too many wrong passwords: the CheeseKeeper erased itself. '
            'Restore your wallet from the recovery phrase.';
      case 'button_timeout':
        return 'The button on the CheeseKeeper was not pressed in time.';
      case 'user_refused':
        return 'You said no on the CheeseKeeper. Nothing was signed or changed.';
      case 'cooling_off':
        final what = payee == null
            ? 'Weakening the cooling-off rule'
            : payee == 'lookalike'
                ? 'This first payment to a NEW address (which looks like one you paid before!)'
                : 'This first payment to a new address';
        return '$what has to wait: your CheeseKeeper will sign it in ${_duration(retryMs)}. '
            'Keep the device powered and send it again then (within the following hour).';
      case 'cancelled':
        return 'Cancelled.';
      case 'already_provisioned':
        return 'This CheeseKeeper already belongs to a wallet. Hold its BOOT button '
            'for 10 seconds to factory-reset it first.';
      case 'not_provisioned':
        return 'This CheeseKeeper is empty (it was reset or never paired). '
            'Set the wallet up again from your recovery phrase.';
      case 'busy':
        return 'The CheeseKeeper is waiting for a button press on another request.';
      case 'timeout':
        return 'The CheeseKeeper did not answer.';
      case 'disconnected':
        return 'The CheeseKeeper disconnected.';
      case 'fault':
        return 'The CheeseKeeper failed its self-test and refuses to operate.';
      case 'wrong_device':
        return 'This is not the CheeseKeeper your wallet is paired with (its identity key '
            'differs). If you factory-reset it, set the wallet up again from your recovery '
            'phrase. Otherwise someone may be impersonating your device: do not continue.';
      case 'old_firmware':
        return 'This CheeseKeeper runs old firmware. Flash firmware 4.x from the '
            'project\'s firmware folder.';
      case 'not_paired':
        return 'This CheeseKeeper is paired with another phone (or another installation of '
            'this app) and only talks to that one. To move it to this phone, hold its BOOT '
            'button for 10 seconds to factory-reset it, then set the wallet up again from '
            'your recovery phrase.';
      case 'unsupported_tx':
        return 'The CheeseKeeper refused to sign: it only signs plain ETH and token '
            'transfers it can read itself (no contract calls, approvals or deployments).';
      case 'bad_tx':
        return 'The CheeseKeeper could not decode the transaction and refused to sign it.';
      case 'device_mismatch':
        return 'The CheeseKeeper read the transaction differently from what you asked to '
            'send, so it was not broadcast. Do not continue: the app or the device may be '
            'compromised.';
      case 'bad_session':
      case 'need_session':
      case 'handshake_failed':
        return 'The secure connection to the CheeseKeeper failed. Reconnect and try again.';
      case 'crypto_error':
        return 'The CheeseKeeper could not complete the cryptographic operation.';
      case 'bad_param':
        return 'The CheeseKeeper rejected the request (invalid data).';
      case 'no_display':
        return 'This CheeseKeeper has no screen, so it cannot show a recovery phrase. '
            'Create the wallet on this phone instead.';
      case 'no_setup':
        return 'The CheeseKeeper is no longer creating a wallet (it was disconnected, '
            'or it waited too long). Nothing was stored: start again for new words.';
      case 'not_shown':
        return 'The CheeseKeeper is not showing the question. Press its BOOT button until '
            'it asks "WORD #… ?".';
      case 'wrong_word':
        return 'That is not the right word. The CheeseKeeper shows your words again: '
            'check your paper against them. The quiz then starts over with other words.';
      case 'cable_only':
        return 'Pairing works only over the USB cable, so nobody in radio range can watch it. '
            'Plug your CheeseKeeper into this phone or computer and connect with the cable.';
      case 'backup_failed':
        return 'Three wrong answers, so your CheeseKeeper threw those words away. Nothing was '
            'stored. Start again and write the new words down carefully.';
      case 'stale':
        return 'The question changed. Look at the CheeseKeeper\'s screen and answer again.';
      case 'not_checked':
        return 'Answer the backup questions first.';
      default:
        return 'CheeseKeeper error: $code';
    }
  }

  @override
  String toString() => message;
}

/// A wallet creation the device has started (see [CkClient.generate]).
class GenerateStart {
  GenerateStart({required this.words, required this.pages, required this.checks, required this.choices});

  /// Words in the phrase, screen pages they take, backup questions asked
  /// and candidates per question.
  final int words;
  final int pages;
  final int checks;
  final int choices;
}

/// The public side of a wallet the device created.
class DeviceWallet {
  DeviceWallet(this.publicKey, this.account);

  /// Uncompressed secp256k1 public key of m/44'/60'/0'/0/0.
  final Uint8List publicKey;

  /// m/44'/60'/0' for MetaMask.
  final AccountKey account;
}

/// A signature from the device plus the transaction as the device read it.
class DeviceSignature {
  DeviceSignature(this.signature, this.summary, {this.payee, this.log});

  /// r||s (64 bytes) over keccak256 of the unsigned transaction.
  final Uint8List signature;

  /// What the device decoded and signed.
  final TxSummary summary;

  /// How the device classed the recipient: 'known', 'new' or 'lookalike'.
  final String? payee;

  /// The device's signing log after this signature.
  final SigningLogState? log;
}

class _Outstanding {
  _Outstanding(this.completer, this.onPending, {this.plain = false});
  final Completer<Map<String, dynamic>> completer;
  final void Function(int timeoutMs)? onPending;
  final bool plain; // sent in clear (hello, or info before a session)
  Timer? timer;
}

class CkClient {
  CkClient(this.transport, {this.timeout = const Duration(seconds: 10)}) {
    _sub = transport.lines.listen(_onLine, onDone: _onDone, onError: (_) => _onDone());
    transport.done.then((_) => _onDone());
  }

  final CkTransport transport;
  final Duration timeout;
  late final StreamSubscription<String> _sub;
  final Map<int, _Outstanding> _outstanding = {};
  int _nextId = 1;
  bool _closed = false;
  SecureSession? _session;
  HelloInfo? _hello;
  ButtonRequest? _button;

  bool get hasSession => _session != null;
  HelloInfo? get helloInfo => _hello;

  /// The last request the device is (or was) waiting for its button on:
  /// read it from an onButton callback to show the payee warnings.
  ButtonRequest? get lastButtonRequest => _button;

  void _onLine(String line) {
    Map<String, dynamic> msg;
    var sealed = false;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
      if (msg.containsKey('c')) {
        sealed = true;
        final s = _session;
        if (s == null) return; // stray sealed line: nothing to do with it
        final inner = jsonDecode(s.open(msg));
        if (inner is! Map<String, dynamic>) return;
        msg = inner;
      }
    } on SessionException {
      _dropSession('bad_session');
      return;
    } catch (_) {
      return; // ignore noise
    }
    // Once the session is open, the device answers sealed requests only inside
    // it. A plaintext line is either the device giving up on the session or
    // something injected on the radio link: never take it as an answer.
    if (!sealed && _session != null) {
      final err = msg['err'];
      if (msg['ok'] == false && (err == 'bad_session' || err == 'need_session')) {
        _dropSession(err as String);
        return;
      }
      final pid = msg['id'];
      if (pid is! int || !(_outstanding[pid]?.plain ?? false)) return;
    }
    var id = msg['id'];
    if (id is! int) {
      // Errors the device could not attribute (e.g. bad_json) go to the
      // oldest outstanding request.
      if (_outstanding.isEmpty) return;
      id = _outstanding.keys.first;
    }
    final out = _outstanding[id];
    if (out == null) return;

    if (msg['ok'] == true && msg['pending'] == 'button') {
      final waitMs = (msg['timeoutMs'] as int?) ?? 30000;
      _button = ButtonRequest.fromJson(msg);
      out.timer?.cancel();
      out.timer = Timer(Duration(milliseconds: waitMs) + const Duration(seconds: 5), () {
        _fail(id as int, CkDeviceException('button_timeout'));
      });
      out.onPending?.call(waitMs);
      return;
    }
    _outstanding.remove(id);
    out.timer?.cancel();
    if (msg['ok'] == true) {
      out.completer.complete(msg);
    } else {
      final code = msg['err'] as String? ?? 'unknown';
      // After these the device has closed its side of the session.
      if (code == 'bad_session' || code == 'need_session' || code == 'wiped') {
        _session?.dispose();
        _session = null;
      }
      out.completer.completeError(CkDeviceException(
        code,
        retryMs: msg['retryMs'] as int? ?? 0,
        failures: msg['failures'] as int?,
        maxFailures: msg['maxFailures'] as int?,
        payee: msg['payee'] as String?,
        coolMinutes: msg['coolMin'] as int?,
      ));
    }
  }

  void _dropSession(String code) {
    _session?.dispose();
    _session = null;
    for (final id in _outstanding.keys.toList()) {
      _fail(id, CkDeviceException(code));
    }
  }

  void _fail(int id, Object error) {
    final out = _outstanding.remove(id);
    out?.timer?.cancel();
    if (out != null && !out.completer.isCompleted) out.completer.completeError(error);
  }

  void _onDone() {
    if (_closed) return;
    _closed = true;
    _session?.dispose();
    _session = null;
    for (final id in _outstanding.keys.toList()) {
      _fail(id, CkDeviceException('disconnected'));
    }
  }

  Future<Map<String, dynamic>> _request(Map<String, dynamic> body,
      {void Function(int timeoutMs)? onPending, bool plain = false, Duration? wait}) async {
    if (_closed || !transport.isConnected) throw CkDeviceException('disconnected');
    final session = _session;
    if (!plain && session == null) throw CkDeviceException('need_session');
    final id = _nextId++;
    final out = _Outstanding(Completer<Map<String, dynamic>>(), onPending, plain: plain);
    out.timer = Timer(wait ?? timeout, () => _fail(id, CkDeviceException('timeout')));
    _outstanding[id] = out;
    final json = jsonEncode({'id': id, ...body});
    try {
      await transport.sendLine(plain ? json : session!.seal(json));
    } catch (e) {
      _fail(id, CkDeviceException('disconnected'));
    }
    return out.completer.future;
  }

  /// Opens the encrypted session. If [expectIdentity] is given (the key
  /// pinned at pairing) a different device is refused with `wrong_device`.
  /// A paired device opens a session only for the phone holding its
  /// [pairingKey] (`not_paired` otherwise). Without a pairing key, a paired
  /// device's hello succeeds with [HelloInfo.sessionOpen] false.
  Future<HelloInfo> hello({Uint8List? expectIdentity, P256KeyPair? pairingKey}) async {
    _session?.dispose();
    _session = null;
    final eph = p256Generate();
    try {
      final Map<String, dynamic> r;
      try {
        r = await _request({'cmd': 'hello', 'epk': toHex(eph.publicKey)}, plain: true);
      } on CkDeviceException catch (e) {
        if (e.code == 'unknown_cmd' || e.code == 'bad_json') throw CkDeviceException('old_firmware');
        rethrow;
      }
      final proto = r['proto'] as int? ?? 0;
      if (proto != ckProtocolVersion) throw CkDeviceException('old_firmware');
      final Uint8List identity, devEph, conf;
      try {
        identity = fromHex(r['idk'] as String);
        devEph = fromHex(r['epk'] as String);
        conf = fromHex(r['conf'] as String);
      } catch (_) {
        throw CkDeviceException('handshake_failed');
      }
      if (expectIdentity != null && !constantTimeEquals(expectIdentity, identity)) {
        throw CkDeviceException('wrong_device');
      }
      final paired = r['paired'] as bool? ?? false;
      final provisioned = r['provisioned'] as bool? ?? false;
      final fw = r['fw'] as String? ?? '?';
      final display = r['display'] as bool? ?? false;
      final touch = r['touch'] as bool? ?? false;
      final seedGen = r['seedgen'] as bool? ?? false;
      if (paired && pairingKey == null) {
        _hello = HelloInfo(fw, proto, provisioned, identity,
            paired: true, sessionOpen: false, display: display, touch: touch, seedGen: seedGen);
        return _hello!;
      }
      try {
        _session = SecureSession.phone(
          ephemeral: eph,
          deviceEphemeral: devEph,
          deviceIdentity: identity,
          confirmation: conf,
          pairing: paired ? pairingKey : null,
        );
      } on SessionException {
        throw CkDeviceException(paired ? 'not_paired' : 'handshake_failed');
      } on FormatException {
        throw CkDeviceException('handshake_failed');
      }
      _hello = HelloInfo(fw, proto, provisioned, identity,
          paired: paired, display: display, touch: touch, seedGen: seedGen);
      return _hello!;
    } finally {
      eph.dispose();
    }
  }

  /// Sends one request (sealed when a session is open) and returns the
  /// device's final answer. For tests and diagnostics.
  Future<Map<String, dynamic>> request(Map<String, dynamic> body,
          {void Function(int timeoutMs)? onPending}) =>
      _request(body, onPending: onPending, plain: _session == null);

  Future<DeviceInfo> info() async =>
      DeviceInfo.fromJson(await _request({'cmd': 'info'}, plain: _session == null));

  /// Pairs an empty device with this wallet: hands it the password verifier
  /// (A), the unwrap key (U), the wallet key (which the device encrypts and
  /// keeps) and this phone's pairing public key (from now on the device
  /// talks only to this phone). [share] tells the device whether A and U
  /// include a phone-held secret ('hardware' / 'software'). Returns the
  /// wallet public key the device stored.
  Future<Uint8List> provision({
    required Uint8List authKey,
    required Uint8List unwrapKey,
    required Uint8List privateKey,
    required Uint8List publicKey,
    required Uint8List phonePairingKey,
    String? share,
    void Function(int timeoutMs)? onButton,
  }) async {
    final r = await _request({
      'cmd': 'provision',
      'auth': toHex(authKey),
      'unwrap': toHex(unwrapKey),
      'key': toHex(privateKey),
      'pub': toHex(publicKey),
      'phone': toHex(phonePairingKey),
      if (share != null) 'share': share,
    }, onPending: onButton);
    return fromHex(r['pub'] as String);
  }

  /// Has an empty device create the wallet itself (firmware 4.2+, needs its
  /// screen). The device makes the 12-word phrase from its own random
  /// generator (mixed with [entropy] from this phone, which cannot make it
  /// predictable), derives the key and shows the words on its screen only.
  /// The user pages through them with BOOT, then answers [confirmWord]
  /// questions; [finishGenerate] stores the wallet. The phone never sees a
  /// word. [authKey], [unwrapKey], [phonePairingKey] and [share] are as for
  /// [provision].
  Future<GenerateStart> generate({
    required Uint8List authKey,
    required Uint8List unwrapKey,
    required Uint8List phonePairingKey,
    String? share,
    Uint8List? entropy,
  }) async {
    final r = await _request({
      'cmd': 'generate',
      'auth': toHex(authKey),
      'unwrap': toHex(unwrapKey),
      'phone': toHex(phonePairingKey),
      if (share != null) 'share': share,
      if (entropy != null) 'entropy': toHex(entropy),
    }, wait: const Duration(seconds: 30)); // PBKDF2-SHA512 on the ESP32
    return GenerateStart(
      words: r['words'] as int? ?? 12,
      pages: r['pages'] as int? ?? 4,
      checks: r['checks'] as int? ?? 2,
      choices: r['choices'] as int? ?? 3,
    );
  }

  /// Answers backup question [question] (1-based) with the candidate the
  /// user picked on the device's screen (0 = A, 1 = B, ...). Only the letter
  /// travels. Returns true once every question is answered; a wrong answer
  /// throws `wrong_word` (the device shows the words again).
  Future<bool> confirmWord(int question, int pick) async {
    final r = await _request({'cmd': 'confirm', 'q': question, 'pick': pick});
    return r['done'] as bool? ?? false;
  }

  /// Stores the wallet the device created (after the pairing prompt and a
  /// button press). Returns its public key and the account key MetaMask
  /// needs.
  Future<DeviceWallet> finishGenerate({void Function(int timeoutMs)? onButton}) async {
    final r = await _request({'cmd': 'finish'}, onPending: onButton);
    try {
      final a = r['account'] as Map<String, dynamic>;
      return DeviceWallet(
        fromHex(r['pub'] as String),
        AccountKey(
          publicKey: fromHex(a['pub'] as String),
          chainCode: fromHex(a['cc'] as String),
          parentFingerprint: a['pfp'] as int,
          masterFingerprint: a['mfp'] as int,
        ),
      );
    } on CkDeviceException {
      rethrow;
    } catch (_) {
      throw CkDeviceException('crypto_error');
    }
  }

  Future<Uint8List> _challenge() async {
    final r = await _request({'cmd': 'challenge'});
    return fromHex(r['nonce'] as String);
  }

  /// Proves the password to the device (login). Releases nothing.
  Future<void> verify(Uint8List authKey) async {
    final nonce = await _challenge();
    await _request({'cmd': 'verify', 'proof': toHex(challengeProof(authKey, labelVerify, nonce))});
  }

  /// Asks the device to sign an unsigned transaction (the exact bytes whose
  /// keccak-256 is signed). The device decodes it itself, refuses anything
  /// but plain ETH / ERC-20 transfers, and signs after a button press.
  Future<DeviceSignature> sign({
    required Uint8List authKey,
    required Uint8List unwrapKey,
    required Uint8List transaction,
    void Function(int timeoutMs)? onButton,
  }) async {
    if (transaction.isEmpty || transaction.length > maxTxBytes) {
      throw ArgumentError('transaction must be 1..$maxTxBytes bytes');
    }
    final hash = keccak256(transaction);
    final nonce = await _challenge();
    final r = await _request({
      'cmd': 'sign',
      'proof': toHex(challengeProof(authKey, labelSign, nonce, hash)),
      'unwrap': toHex(unwrapKey),
      'tx': toHex(transaction),
    }, onPending: onButton);
    final Uint8List sig;
    final TxSummary summary;
    try {
      sig = fromHex(r['sig'] as String);
      summary = TxSummary.fromJson(r['tx'] as Map<String, dynamic>);
    } catch (_) {
      throw CkDeviceException('crypto_error');
    }
    if (sig.length != 64) throw CkDeviceException('crypto_error');
    final log = r['log'];
    return DeviceSignature(sig, summary,
        payee: r['payee'] as String?,
        log: log is Map<String, dynamic> ? SigningLogState.fromJson(log) : null);
  }

  /// Sets the cooling-off delay for first payments to new payees (minutes,
  /// 0 = off; needs the password and a button press). A weaker setting than
  /// the current one first waits out the current delay: the device then
  /// answers `cooling_off` and the same request has to be sent again later.
  /// Returns the policy now in force.
  Future<int> setPolicy(Uint8List authKey, int minutes,
      {void Function(int timeoutMs)? onButton}) async {
    final nonce = await _challenge();
    final r = await _request({
      'cmd': 'policy',
      'proof': toHex(policyProof(authKey, nonce, minutes)),
      'coolMin': minutes,
    }, onPending: onButton);
    return r['coolMin'] as int? ?? minutes;
  }

  /// Erases the device (needs the password and a button press).
  Future<void> wipe(Uint8List authKey, {void Function(int timeoutMs)? onButton}) async {
    final nonce = await _challenge();
    await _request({'cmd': 'wipe', 'proof': toHex(challengeProof(authKey, labelWipe, nonce))},
        onPending: onButton);
    _session?.dispose();
    _session = null; // the device rotated its identity
  }

  /// Puts the wallet's address on the device's own screen for a minute
  /// (firmware 4.3+) and returns the address the device computed from its
  /// stored key, so the user can compare it with the app's receive page.
  Future<String> showAddress() async {
    try {
      final r = await _request({'cmd': 'show'});
      final a = r['address'];
      if (a is! String) throw CkDeviceException('crypto_error');
      return a;
    } on CkDeviceException catch (e) {
      if (e.code == 'unknown_cmd') throw CkDeviceException('old_firmware');
      rethrow;
    }
  }

  /// Aborts a request that is waiting for the button.
  Future<void> cancel() async {
    try {
      await _request({'cmd': 'cancel'});
    } on CkDeviceException {
      // nothing pending / already gone
    }
  }

  Future<void> dispose() async {
    _onDone();
    await _sub.cancel();
  }
}
