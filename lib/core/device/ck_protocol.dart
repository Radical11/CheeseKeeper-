// Client side of the CheeseKeeper device protocol (version 2): newline-
// delimited JSON, independent of how bytes travel (BLE, the in-app
// simulator, or the PC build of the firmware used by the tests).
// See docs/PROTOCOL.md.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/ck_crypto.dart';

/// Protocol version this app speaks.
const int ckProtocolVersion = 2;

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
        failures = j['failures'] as int? ?? 0,
        maxFailures = j['maxFailures'] as int? ?? 0,
        lockedMs = j['lockedMs'] as int? ?? 0,
        requiresButton = j['button'] as bool? ?? true,
        session = j['session'] as bool? ?? false;

  final String firmware;
  final int protocol;
  final bool provisioned;
  final int failures;
  final int maxFailures;
  final int lockedMs;
  final bool requiresButton;
  final bool session;
}

/// Result of the session handshake.
class HelloInfo {
  HelloInfo(this.firmware, this.protocol, this.provisioned, this.identity);
  final String firmware;
  final int protocol;
  final bool provisioned;

  /// The device's long-term P-256 identity key (pinned at pairing).
  final Uint8List identity;

  String get fingerprint => identityFingerprint(identity);
}

class CkDeviceException implements Exception {
  CkDeviceException(this.code, {this.retryMs = 0, this.failures, this.maxFailures});

  final String code;
  final int retryMs;
  final int? failures;
  final int? maxFailures;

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
        return 'This CheeseKeeper runs old firmware. Flash firmware 2.x from the '
            'project\'s firmware folder.';
      case 'bad_session':
      case 'need_session':
      case 'handshake_failed':
        return 'The secure connection to the CheeseKeeper failed. Reconnect and try again.';
      case 'crypto_error':
        return 'The CheeseKeeper could not complete the cryptographic operation.';
      case 'bad_param':
        return 'The CheeseKeeper rejected the request (invalid data).';
      default:
        return 'CheeseKeeper error: $code';
    }
  }

  @override
  String toString() => message;
}

class _Outstanding {
  _Outstanding(this.completer, this.onPending);
  final Completer<Map<String, dynamic>> completer;
  final void Function(int timeoutMs)? onPending;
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

  bool get hasSession => _session != null;
  HelloInfo? get helloInfo => _hello;

  void _onLine(String line) {
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
      if (msg.containsKey('c')) {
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
      {void Function(int timeoutMs)? onPending, bool plain = false}) async {
    if (_closed || !transport.isConnected) throw CkDeviceException('disconnected');
    final session = _session;
    if (!plain && session == null) throw CkDeviceException('need_session');
    final id = _nextId++;
    final out = _Outstanding(Completer<Map<String, dynamic>>(), onPending);
    out.timer = Timer(timeout, () => _fail(id, CkDeviceException('timeout')));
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
  Future<HelloInfo> hello({Uint8List? expectIdentity}) async {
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
      try {
        _session = SecureSession.phone(
          ephemeral: eph,
          deviceEphemeral: devEph,
          deviceIdentity: identity,
          confirmation: conf,
        );
      } on SessionException {
        throw CkDeviceException('handshake_failed');
      } on FormatException {
        throw CkDeviceException('handshake_failed');
      }
      _hello = HelloInfo(r['fw'] as String? ?? '?', proto, r['provisioned'] as bool? ?? false,
          identity);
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
  /// (A), the unwrap key (U) and the wallet key, which the device encrypts
  /// and keeps. Returns the public key the device derived from that key.
  Future<Uint8List> provision({
    required Uint8List authKey,
    required Uint8List unwrapKey,
    required Uint8List privateKey,
    required Uint8List publicKey,
    void Function(int timeoutMs)? onButton,
  }) async {
    final r = await _request({
      'cmd': 'provision',
      'auth': toHex(authKey),
      'unwrap': toHex(unwrapKey),
      'key': toHex(privateKey),
      'pub': toHex(publicKey),
    }, onPending: onButton);
    return fromHex(r['pub'] as String);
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

  /// Asks the device to sign a 32-byte hash (after a button press).
  /// Returns r||s (64 bytes).
  Future<Uint8List> sign({
    required Uint8List authKey,
    required Uint8List unwrapKey,
    required Uint8List hash,
    void Function(int timeoutMs)? onButton,
  }) async {
    if (hash.length != 32) throw ArgumentError('hash must be 32 bytes');
    final nonce = await _challenge();
    final r = await _request({
      'cmd': 'sign',
      'proof': toHex(challengeProof(authKey, labelSign, nonce, hash)),
      'unwrap': toHex(unwrapKey),
      'hash': toHex(hash),
    }, onPending: onButton);
    final sig = fromHex(r['sig'] as String);
    if (sig.length != 64) throw CkDeviceException('crypto_error');
    return sig;
  }

  /// Erases the device (needs the password and a button press).
  Future<void> wipe(Uint8List authKey, {void Function(int timeoutMs)? onButton}) async {
    final nonce = await _challenge();
    await _request({'cmd': 'wipe', 'proof': toHex(challengeProof(authKey, labelWipe, nonce))},
        onPending: onButton);
    _session?.dispose();
    _session = null; // the device rotated its identity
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
