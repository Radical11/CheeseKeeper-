// In-app simulation of the CheeseKeeper firmware (a Dart port of
// firmware/cheesekeeper/ck_core.cpp, protocol 3) so the app can be demoed and
// developed without an ESP32. It is only offered in debug builds: a simulated
// device lives on the phone itself, so it gives NO hardware protection.
//
// The protocol test-suite runs against both this class and the real firmware
// core (compiled for the PC), which keeps the two in step.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show InvalidCipherTextException;
import 'package:web3dart/crypto.dart' as eth;

import '../chain/tx_policy.dart';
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
    this.fastLockout = false,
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

  /// Tests only: lockout delays divided by 10.
  final bool fastLockout;

  final _out = StreamController<String>.broadcast();
  final _done = Completer<void>();
  bool _connected = false;
  bool _started = false;

  // Persistent state (the ESP32's NVS).
  Uint8List? _auth;
  Uint8List? _secret;
  Uint8List? _wrapped; // nonce12 || ct32 || tag16
  Uint8List? _walletPub;
  Uint8List? _phone; // pairing key of the paired phone
  int _failures = 0;
  late P256KeyPair _identity;

  DateTime _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
  SecureSession? _session;
  bool _replySealed = false; // answer the current request inside the session

  Uint8List? _challenge;
  DateTime? _challengeAt;

  String? _pendingKind; // provision | sign | wipe
  int? _pendingId;
  Map<String, Uint8List> _pending = {};
  TxSummary? _pendingTx;

  /// The last transaction shown "on the device" (its serial console).
  String? lastShownTransaction;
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
    _closeSession();
    _challenge = null;
    if (!_done.isCompleted) _done.complete();
    await _out.close();
  }

  /// Simulates the physical confirmation button.
  void pressButton() {
    if (_pendingKind != null) {
      _replySealed = true; // pending requests always came in sealed
      _completePending();
    }
  }

  /// Simulates holding the button for 10 s. Like the real device, the link's
  /// session ends: the phone has to open a new one with the new identity.
  Future<void> factoryReset() async {
    await _reset();
    _closeSession();
  }

  Future<void> _reset() async {
    _clearPending();
    _challenge = null;
    _auth = null;
    _secret = null;
    _wrapped = null;
    _walletPub = null;
    _phone = null;
    _failures = 0;
    _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _identity = p256Generate(); // a reset device is a new device
    await _persist();
  }

  // ------------------------------------------------------------ storage --

  Future<void> _restore() async {
    final raw = _load == null ? null : await _load();
    final m = raw == null ? const <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
    Uint8List? hex(String k) => m[k] == null ? null : fromHex(m[k] as String);
    _auth = hex('auth');
    _secret = hex('secret');
    _wrapped = hex('wkey');
    _walletPub = hex('wpub');
    _phone = hex('phone3');
    _failures = m['fails'] as int? ?? 0;
    final idPriv = hex('idpriv'), idPub = hex('idpub');
    if (idPriv != null && idPub != null) {
      _identity = P256KeyPair(idPriv, idPub);
    } else {
      _identity = p256Generate();
      await _persist();
    }
    _lockUntil = DateTime.now().add(_lockoutDelay(_failures));
  }

  Future<void> _persist() async {
    if (_save == null) return;
    await _save(jsonEncode({
      if (_auth != null) 'auth': toHex(_auth!),
      if (_secret != null) 'secret': toHex(_secret!),
      if (_wrapped != null) 'wkey': toHex(_wrapped!),
      if (_walletPub != null) 'wpub': toHex(_walletPub!),
      if (_phone != null) 'phone3': toHex(_phone!),
      'fails': _failures,
      'idpriv': toHex(_identity.privateKey),
      'idpub': toHex(_identity.publicKey),
    }));
  }

  bool get _provisioned =>
      _auth != null && _secret != null && _wrapped != null && _walletPub != null && _phone != null;

  Duration _lockoutDelay(int failures) {
    const table = [0, 0, 0, 5000, 15000, 30000, 60000, 300000, 900000, 3600000];
    final ms = failures < table.length ? table[failures] : table.last;
    return Duration(milliseconds: fastLockout ? ms ~/ 10 : ms);
  }

  // ----------------------------------------------------------- protocol --

  void _emit(Map<String, dynamic> msg, {bool plain = false}) {
    if (!_connected || _out.isClosed) return;
    final json = jsonEncode(msg);
    final line = (_session != null && _replySealed && !plain) ? _session!.seal(json) : json;
    // Deliver asynchronously, like a radio would.
    scheduleMicrotask(() {
      if (!_out.isClosed) _out.add(line);
    });
  }

  void _error(int? id, String code, {int retryMs = 0}) {
    final plain = code == 'bad_session' || code == 'need_session';
    _emit({
      if (id != null && id >= 0) 'id': id,
      'ok': false,
      'err': code,
      if (retryMs > 0) 'retryMs': retryMs,
      if (code == 'bad_proof') ...{'failures': _failures, 'maxFailures': maxFailures},
    }, plain: plain);
  }

  void _ok(int? id, [Map<String, dynamic> extra = const {}]) =>
      _emit({if (id != null && id >= 0) 'id': id, 'ok': true, ...extra});

  void _closeSession() {
    _session?.dispose();
    _session = null;
  }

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
    _replySealed = false;
    if (req.containsKey('c')) {
      final s = _session;
      if (s == null) return _error(null, 'need_session');
      try {
        final inner = jsonDecode(s.open(req));
        _replySealed = true;
        if (inner is! Map<String, dynamic>) return _error(null, 'bad_json');
        return _dispatch(inner, sealed: true);
      } on SessionException {
        _closeSession();
        return _error(null, 'bad_session');
      } on FormatException {
        return _error(null, 'bad_json');
      }
    }
    return _dispatch(req, sealed: false);
  }

  Future<void> _dispatch(Map<String, dynamic> req, {required bool sealed}) async {
    final id = req['id'] is int ? req['id'] as int : -1;
    final cmd = req['cmd'] as String? ?? '';

    if (cmd == 'info') {
      final lockedMs = _lockUntil.difference(DateTime.now()).inMilliseconds;
      return _ok(id, {
        'fw': '3.1.0-sim',
        'proto': ckProtocolVersion,
        'provisioned': _provisioned,
        'paired': _provisioned,
        'failures': _failures,
        'maxFailures': maxFailures,
        'lockedMs': lockedMs > 0 ? lockedMs : 0,
        'button': requireButton,
        'pending': _pendingKind != null,
        'session': _session != null,
      });
    }
    if (cmd == 'hello') return _hello(id, req['epk']);
    if (!sealed) return _error(id, 'need_session');

    if (cmd == 'cancel') {
      if (_pendingKind == null) return _ok(id);
      final pid = _pendingId;
      _clearPending();
      _error(pid, 'cancelled');
      if (pid != id) _ok(id);
      return;
    }
    if (_pendingKind != null) return _error(id, 'busy');

    Uint8List? hex(String k, int len) {
      try {
        final v = fromHex(req[k] as String? ?? '');
        return v.length == len ? v : null;
      } catch (_) {
        return null;
      }
    }

    switch (cmd) {
      case 'provision':
        if (_provisioned) return _error(id, 'already_provisioned');
        final auth = hex('auth', 32), unwrap = hex('unwrap', 32), key = hex('key', 32);
        final pub = hex('pub', 65), phone = hex('phone', 65);
        if (auth == null || unwrap == null || key == null || pub == null || phone == null) {
          return _error(id, 'bad_param');
        }
        try {
          if (!constantTimeEquals(ethPublicKey(key), pub)) return _error(id, 'bad_param');
          p256Ecdh(_identity.privateKey, phone); // must be a valid P-256 point
        } catch (_) {
          return _error(id, 'bad_param');
        }
        _pending = {'auth': auth, 'unwrap': unwrap, 'key': key, 'pub': pub, 'phone': phone};
        return _startPending('provision', id);
      case 'challenge':
        if (!_provisioned) return _error(id, 'not_provisioned');
        _challenge = randomBytes(16);
        _challengeAt = DateTime.now();
        return _ok(id, {'nonce': toHex(_challenge!)});
      case 'verify':
        if (!await _checkProof(id, labelVerify, req['proof'], const [])) return;
        _failures = 0;
        _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
        await _persist();
        return _ok(id);
      case 'sign':
        final unwrap = hex('unwrap', 32);
        Uint8List? tx;
        try {
          tx = fromHex(req['tx'] as String? ?? '');
        } catch (_) {
          tx = null;
        }
        if (tx == null || tx.isEmpty || tx.length > maxTxBytes || unwrap == null) {
          return _error(id, 'bad_param');
        }
        final TxSummary summary;
        try {
          summary = parseUnsignedTx(tx);
        } on TxRejected catch (e) {
          return _error(id, e.code);
        }
        final hash = eth.keccak256(tx);
        if (!await _checkProof(id, labelSign, req['proof'], hash)) return;
        final key = _unwrap(unwrap);
        if (key == null) {
          if (_failures >= maxFailures) {
            await _reset();
            _error(id, 'wiped');
            _closeSession();
            return;
          }
          return _error(id, 'bad_proof', retryMs: _lockoutDelay(_failures).inMilliseconds);
        }
        wipe(key);
        _failures = 0;
        _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
        await _persist();
        _pending = {'unwrap': unwrap, 'hash': hash};
        _pendingTx = summary;
        lastShownTransaction = summary.toString();
        return _startPending('sign', id);
      case 'wipe':
        if (!await _checkProof(id, labelWipe, req['proof'], const [])) return;
        _failures = 0;
        await _persist();
        return _startPending('wipe', id);
      default:
        return _error(id, 'unknown_cmd');
    }
  }

  void _hello(int id, Object? epkHex) {
    Uint8List peer;
    try {
      peer = fromHex(epkHex as String? ?? '');
      if (peer.length != 65 || peer[0] != 4) throw const FormatException();
    } catch (_) {
      return _error(id, 'bad_param');
    }
    _closeSession();
    _challenge = null;
    _clearPending();
    final eph = p256Generate();
    try {
      // Once paired, the session also needs the phone's pairing key.
      final paired = _provisioned;
      final (session, conf) = SecureSession.device(
        phoneEphemeral: peer,
        ephemeral: eph,
        identity: _identity,
        phonePairing: paired ? _phone : null,
      );
      _ok(id, {
        'proto': ckProtocolVersion,
        'fw': '3.1.0-sim',
        'provisioned': _provisioned,
        'paired': paired,
        'epk': toHex(eph.publicKey),
        'idk': toHex(_identity.publicKey),
        'conf': toHex(conf),
      });
      _session = session; // replies after this one are sealed
    } on FormatException {
      _error(id, 'bad_param');
    } finally {
      eph.dispose();
    }
  }

  Future<bool> _checkProof(int id, String label, Object? proofHex, List<int> extra) async {
    if (!_provisioned) {
      _error(id, 'not_provisioned');
      return false;
    }
    final now = DateTime.now();
    if (now.isBefore(_lockUntil)) {
      _error(id, 'locked', retryMs: _lockUntil.difference(now).inMilliseconds);
      return false;
    }
    Uint8List proof;
    try {
      proof = fromHex(proofHex as String? ?? '');
    } catch (_) {
      _error(id, 'bad_param');
      return false;
    }
    if (proof.length != 32) {
      _error(id, 'bad_param');
      return false;
    }
    if (_challenge == null || now.difference(_challengeAt!) > challengeTtl) {
      _challenge = null;
      _error(id, 'no_challenge');
      return false;
    }
    final nonce = _challenge!;
    _challenge = null;

    _failures++;
    _lockUntil = DateTime.now().add(_lockoutDelay(_failures));
    await _persist();
    final expected = challengeProof(_auth!, label, nonce, extra);
    if (!constantTimeEquals(expected, proof)) {
      if (_failures >= maxFailures) {
        await _reset();
        _error(id, 'wiped');
        _closeSession();
        return false;
      }
      _error(id, 'bad_proof', retryMs: _lockoutDelay(_failures).inMilliseconds);
      return false;
    }
    return true;
  }

  Uint8List _wrapKey(Uint8List unwrap) => labelledMac(unwrap, labelWrap, _secret!);

  Uint8List _wrapAad(Uint8List pub) =>
      Uint8List.fromList([...utf8.encode(labelWrappedKeyAad), ...pub]);

  Uint8List? _unwrap(Uint8List unwrap) {
    final w = _wrapped!;
    final k = _wrapKey(unwrap);
    try {
      return aesGcm(false, k, w.sublist(0, 12), _wrapAad(_walletPub!), w.sublist(12));
    } on InvalidCipherTextException {
      return null;
    } on ArgumentError {
      return null;
    } finally {
      wipe(k);
    }
  }

  void _startPending(String kind, int id) {
    _pendingKind = kind;
    _pendingId = id;
    if (!requireButton) {
      _completePending();
      return;
    }
    _ok(id, {
      'pending': 'button',
      'timeoutMs': buttonTimeout.inMilliseconds,
      if (kind == 'sign' && _pendingTx != null) 'tx': _pendingTx!.toJson(),
    });
    _pendingTimer = Timer(buttonTimeout, () {
      final pid = _pendingId;
      _clearPending();
      _replySealed = true;
      _error(pid, 'button_timeout');
    });
    if (autoPressAfter != null) {
      _autoPress = Timer(autoPressAfter!, pressButton);
    }
  }

  Future<void> _completePending() async {
    final kind = _pendingKind;
    final id = _pendingId;
    final p = _pending;
    final txSummary = _pendingTx;
    _clearPending(wipeData: false);
    switch (kind) {
      case 'wipe':
        await _reset();
        _ok(id, {'wiped': true});
        _closeSession();
      case 'provision':
        _secret = randomBytes(32);
        _walletPub = p['pub'];
        final nonce = randomBytes(12);
        final k = _wrapKey(p['unwrap']!);
        _wrapped = Uint8List.fromList([...nonce, ...aesGcm(true, k, nonce, _wrapAad(_walletPub!), p['key']!)]);
        wipe(k);
        _auth = p['auth'];
        _phone = p['phone'];
        _failures = 0;
        await _persist();
        wipe(p['key']);
        wipe(p['unwrap']);
        _ok(id, {'pub': toHex(_walletPub!)});
      case 'sign':
        final key = _unwrap(p['unwrap']!);
        wipe(p['unwrap']);
        if (key == null) return _error(id, 'crypto_error');
        final sig = eth.sign(p['hash']!, key);
        wipe(key);
        _ok(id, {
          'sig': toHex([...bigIntTo32(sig.r), ...bigIntTo32(sig.s)]),
          'tx': txSummary!.toJson(),
        });
    }
  }

  void _clearPending({bool wipeData = true}) {
    _pendingTimer?.cancel();
    _autoPress?.cancel();
    _pendingTimer = null;
    _autoPress = null;
    _pendingKind = null;
    _pendingId = null;
    _pendingTx = null;
    if (wipeData) {
      for (final v in _pending.values) {
        if (!identical(v, _auth) && !identical(v, _phone)) wipe(v);
      }
    }
    _pending = {};
  }
}
