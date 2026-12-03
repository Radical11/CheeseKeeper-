// Client side of the CheeseKeeper device protocol: newline-delimited JSON
// requests/responses, independent of how bytes travel (BLE, the in-app
// simulator, or the PC simulator used by the tests). See docs/PROTOCOL.md.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/ck_crypto.dart';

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
        requiresButton = j['button'] as bool? ?? true;

  final String firmware;
  final int protocol;
  final bool provisioned;
  final int failures;
  final int maxFailures;
  final int lockedMs;
  final bool requiresButton;
}

class CkDeviceException implements Exception {
  CkDeviceException(this.code, {this.retryMs = 0, this.failures, this.maxFailures});

  final String code;
  final int retryMs;
  final int? failures;
  final int? maxFailures;

  String get message {
    switch (code) {
      case 'bad_proof':
        final left = (maxFailures != null && failures != null) ? maxFailures! - failures! : null;
        return 'Wrong password.${left != null ? ' $left attempts left before the device erases itself.' : ''}';
      case 'locked':
        return 'Too many wrong passwords. Try again in ${(retryMs / 1000).ceil()} s.';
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
        return 'This CheeseKeeper is empty (it was reset or never paired).';
      case 'busy':
        return 'The CheeseKeeper is waiting for a button press on another request.';
      case 'timeout':
        return 'The CheeseKeeper did not answer.';
      case 'disconnected':
        return 'The CheeseKeeper disconnected.';
      case 'fault':
        return 'The CheeseKeeper failed its self-test and refuses to operate.';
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

  void _onLine(String line) {
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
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
      out.completer.completeError(CkDeviceException(
        msg['err'] as String? ?? 'unknown',
        retryMs: msg['retryMs'] as int? ?? 0,
        failures: msg['failures'] as int?,
        maxFailures: msg['maxFailures'] as int?,
      ));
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
    for (final id in _outstanding.keys.toList()) {
      _fail(id, CkDeviceException('disconnected'));
    }
  }

  Future<Map<String, dynamic>> _request(Map<String, dynamic> body,
      {void Function(int timeoutMs)? onPending}) async {
    if (_closed || !transport.isConnected) throw CkDeviceException('disconnected');
    final id = _nextId++;
    final out = _Outstanding(Completer<Map<String, dynamic>>(), onPending);
    out.timer = Timer(timeout, () => _fail(id, CkDeviceException('timeout')));
    _outstanding[id] = out;
    try {
      await transport.sendLine(jsonEncode({'id': id, ...body}));
    } catch (e) {
      _fail(id, CkDeviceException('disconnected'));
    }
    return out.completer.future;
  }

  Future<DeviceInfo> info() async => DeviceInfo.fromJson(await _request({'cmd': 'info'}));

  /// Pairs an empty device with this wallet. Returns the device secret S.
  Future<Uint8List> provision(Uint8List authKey, {void Function(int timeoutMs)? onButton}) async {
    final r = await _request({'cmd': 'provision', 'auth': toHex(authKey)}, onPending: onButton);
    return unmaskDeviceSecret(authKey, fromHex(r['nonce'] as String), fromHex(r['secret'] as String));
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

  /// Asks the device for its secret; it requires a button press.
  Future<Uint8List> unlock(Uint8List authKey, {void Function(int timeoutMs)? onButton}) async {
    final nonce = await _challenge();
    final r = await _request(
      {'cmd': 'unlock', 'proof': toHex(challengeProof(authKey, labelUnlock, nonce))},
      onPending: onButton,
    );
    return unmaskDeviceSecret(authKey, nonce, fromHex(r['secret'] as String));
  }

  /// Erases the device (needs the password and a button press).
  Future<void> wipe(Uint8List authKey, {void Function(int timeoutMs)? onButton}) async {
    final nonce = await _challenge();
    await _request({'cmd': 'wipe', 'proof': toHex(challengeProof(authKey, labelWipe, nonce))},
        onPending: onButton);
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
