// In-app simulation of the CheeseKeeper firmware (a Dart port of
// firmware/cheesekeeper/ck_core.cpp) so the app can be demoed and developed
// without an ESP32. It is only offered in debug builds: a simulated device
// lives on the phone itself, so it gives NO second-factor protection.
//
// The protocol test-suite runs against both this class and the real firmware
// core (compiled for the PC), which keeps the two in step.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../crypto/ck_crypto.dart';
import 'ck_protocol.dart';

typedef SimStateLoad = Future<String?> Function();
typedef SimStateSave = Future<void> Function(String state);

class SimulatedDevice implements CkTransport {
  SimulatedDevice({
    SimStateLoad? load,
    SimStateSave? save,
    this.autoPressAfter = const Duration(milliseconds: 1200),
    this.buttonTimeout = const Duration(seconds: 30),
    this.challengeTtl = const Duration(seconds: 60),
    this.maxFailures = 10,
    this.requireButton = true,
  })  : _load = load,
        _save = save;

  static const String simulatorId = 'simulator';

  final SimStateLoad? _load;
  final SimStateSave? _save;

  /// Simulated user pressing the button; null = only [pressButton].
  final Duration? autoPressAfter;
  final Duration buttonTimeout;
  final Duration challengeTtl;
  final int maxFailures;
  final bool requireButton;

  final _out = StreamController<String>.broadcast();
  final _done = Completer<void>();
  bool _connected = false;
  bool _started = false;

  Uint8List? _auth;
  Uint8List? _secret;
  int _failures = 0;
  DateTime _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);

  Uint8List? _challenge;
  DateTime? _challengeAt;

  String? _pendingKind; // provision | unlock | wipe
  int? _pendingId;
  Uint8List? _pendingNonce;
  Uint8List? _pendingAuth;
  Timer? _pendingTimer;
  Timer? _autoPress;

  @override
  String get id => simulatorId;
  @override
  String get name => 'Simulated CheeseKeeper';
  @override
  bool get isConnected => _connected;
  @override
  Stream<String> get lines => _out.stream;
  @override
  Future<void> get done => _done.future;

  bool get awaitingButton => _pendingKind != null;

  Future<void> connect() async {
    if (!_started) {
      await _restore();
      _started = true;
    }
    _connected = true;
  }

  @override
  Future<void> close() async {
    _connected = false;
    _clearPending();
    _challenge = null;
    if (!_done.isCompleted) _done.complete();
    await _out.close();
  }

  /// Simulates the physical confirmation button.
  void pressButton() {
    if (_pendingKind != null) _completePending();
  }

  /// Simulates holding the button for 10 s.
  Future<void> factoryReset() async {
    _clearPending();
    _auth = null;
    _secret = null;
    _failures = 0;
    await _persist();
  }

  // ------------------------------------------------------------ storage --

  Future<void> _restore() async {
    final raw = _load == null ? null : await _load();
    if (raw == null) return;
    final m = jsonDecode(raw) as Map<String, dynamic>;
    _auth = m['auth'] == null ? null : fromHex(m['auth'] as String);
    _secret = m['secret'] == null ? null : fromHex(m['secret'] as String);
    _failures = m['fails'] as int? ?? 0;
    final delay = _lockoutDelay(_failures);
    _lockUntil = DateTime.now().add(delay);
  }

  Future<void> _persist() async {
    if (_save == null) return;
    await _save(jsonEncode({
      if (_auth != null) 'auth': toHex(_auth!),
      if (_secret != null) 'secret': toHex(_secret!),
      'fails': _failures,
    }));
  }

  bool get _provisioned => _auth != null && _secret != null;

  static Duration _lockoutDelay(int failures) {
    if (failures < 3) return Duration.zero;
    final shift = failures - 3;
    if (shift > 8) return const Duration(minutes: 5);
    final ms = 1000 << shift;
    return Duration(milliseconds: ms > 300000 ? 300000 : ms);
  }

  // ----------------------------------------------------------- protocol --

  void _send(Map<String, dynamic> msg) {
    if (_connected && !_out.isClosed) {
      // Deliver asynchronously, like a radio would.
      scheduleMicrotask(() {
        if (!_out.isClosed) _out.add(jsonEncode(msg));
      });
    }
  }

  void _error(int? id, String code, {int retryMs = 0}) => _send({
        if (id != null && id >= 0) 'id': id,
        'ok': false,
        'err': code,
        if (retryMs > 0) 'retryMs': retryMs,
        if (code == 'bad_proof') ...{'failures': _failures, 'maxFailures': maxFailures},
      });

  void _ok(int? id, [Map<String, dynamic> extra = const {}]) =>
      _send({if (id != null && id >= 0) 'id': id, 'ok': true, ...extra});

  @override
  Future<void> sendLine(String line) async {
    if (!_connected) throw StateError('not connected');
    Map<String, dynamic> req;
    try {
      final d = jsonDecode(line);
      if (d is! Map<String, dynamic>) throw const FormatException();
      req = d;
    } catch (_) {
      return _error(null, 'bad_json');
    }
    final id = req['id'] is int ? req['id'] as int : -1;
    final cmd = req['cmd'] as String? ?? '';

    if (cmd == 'info') {
      final lockedMs = _lockUntil.difference(DateTime.now()).inMilliseconds;
      return _ok(id, {
        'fw': '1.0.0-sim',
        'proto': 1,
        'provisioned': _provisioned,
        'failures': _failures,
        'maxFailures': maxFailures,
        'lockedMs': lockedMs > 0 ? lockedMs : 0,
        'button': requireButton,
        'pending': _pendingKind != null,
      });
    }
    if (cmd == 'cancel') {
      if (_pendingKind == null) return _ok(id);
      final pid = _pendingId;
      _clearPending();
      _error(pid, 'cancelled');
      if (pid != id) _ok(id);
      return;
    }
    if (_pendingKind != null) return _error(id, 'busy');

    switch (cmd) {
      case 'provision':
        if (_provisioned) return _error(id, 'already_provisioned');
        Uint8List auth;
        try {
          auth = fromHex(req['auth'] as String? ?? '');
        } catch (_) {
          return _error(id, 'bad_param');
        }
        if (auth.length != 32) return _error(id, 'bad_param');
        _pendingAuth = auth;
        return _startPending('provision', id);
      case 'challenge':
        if (!_provisioned) return _error(id, 'not_provisioned');
        _challenge = randomBytes(16);
        _challengeAt = DateTime.now();
        return _ok(id, {'nonce': toHex(_challenge!)});
      case 'verify':
      case 'unlock':
      case 'wipe':
        return _proof(id, cmd, req['proof'] as String? ?? '');
      default:
        return _error(id, 'unknown_cmd');
    }
  }

  Future<void> _proof(int id, String cmd, String proofHex) async {
    if (!_provisioned) return _error(id, 'not_provisioned');
    final now = DateTime.now();
    if (now.isBefore(_lockUntil)) {
      return _error(id, 'locked', retryMs: _lockUntil.difference(now).inMilliseconds);
    }
    Uint8List proof;
    try {
      proof = fromHex(proofHex);
    } catch (_) {
      return _error(id, 'bad_param');
    }
    if (proof.length != 32) return _error(id, 'bad_param');
    if (_challenge == null ||
        now.difference(_challengeAt!) > challengeTtl) {
      _challenge = null;
      return _error(id, 'no_challenge');
    }
    final nonce = _challenge!;
    _challenge = null;

    final label = cmd == 'unlock' ? labelUnlock : (cmd == 'wipe' ? labelWipe : labelVerify);
    _failures++;
    _lockUntil = DateTime.now().add(_lockoutDelay(_failures));
    await _persist();
    final expected = challengeProof(_auth!, label, nonce);
    if (!constantTimeEquals(expected, proof)) {
      if (_failures >= maxFailures) {
        await factoryReset();
        return _error(id, 'wiped');
      }
      return _error(id, 'bad_proof', retryMs: _lockoutDelay(_failures).inMilliseconds);
    }
    _failures = 0;
    _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
    await _persist();
    if (cmd == 'verify') return _ok(id);
    _pendingNonce = nonce;
    _startPending(cmd, id);
  }

  void _startPending(String kind, int id) {
    _pendingKind = kind;
    _pendingId = id;
    if (!requireButton) {
      _completePending();
      return;
    }
    _ok(id, {'pending': 'button', 'timeoutMs': buttonTimeout.inMilliseconds});
    _pendingTimer = Timer(buttonTimeout, () {
      final pid = _pendingId;
      _clearPending();
      _error(pid, 'button_timeout');
    });
    if (autoPressAfter != null) {
      _autoPress = Timer(autoPressAfter!, pressButton);
    }
  }

  Future<void> _completePending() async {
    final kind = _pendingKind;
    final id = _pendingId;
    var nonce = _pendingNonce;
    final auth = _pendingAuth;
    _clearPending();
    if (kind == 'wipe') {
      await factoryReset();
      return _ok(id, {'wiped': true});
    }
    if (kind == 'provision') {
      _auth = auth;
      _secret = randomBytes(32);
      _failures = 0;
      await _persist();
      nonce = randomBytes(16);
    }
    final mask = labelledMac(_auth!, labelTransport, nonce!);
    _ok(id, {
      if (kind == 'provision') 'nonce': toHex(nonce),
      'secret': toHex(xorBytes(_secret!, mask)),
    });
  }

  void _clearPending() {
    _pendingTimer?.cancel();
    _autoPress?.cancel();
    _pendingTimer = null;
    _autoPress = null;
    _pendingKind = null;
    _pendingId = null;
    _pendingNonce = null;
    _pendingAuth = null;
  }
}
