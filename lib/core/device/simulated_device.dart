// In-app simulation of the CheeseKeeper firmware (a Dart port of
// firmware/cheesekeeper/ck_core.cpp, protocol 4) so the app can be demoed and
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
    this.holdTime = const Duration(seconds: 5),
    this.coolUnit = const Duration(minutes: 1),
  })  : _load = load,
        _save = save;

  static const String simulatorId = 'simulator';
  static const String firmware = '4.0.1-sim';
  static const int payeeMax = 64;
  static const int coolSlots = 4;
  static const int coolMaxMinutes = 1440;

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

  /// How long the button must be held to sign for a lookalike address.
  final Duration holdTime;

  /// One cooling-off "minute" (tests shorten it).
  final Duration coolUnit;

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
  Uint8List? _payeesBlob; // nonce12 || AES-GCM(payee key, list) (see _payeeKey)
  int _coolMinutes = 0;
  int _share = 0; // 0 none, 1 software, 2 hardware
  int _logCount = 0;
  Uint8List _logHead = Uint8List(32);

  DateTime _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
  SecureSession? _session;
  bool _replySealed = false; // answer the current request inside the session

  Uint8List? _challenge;
  DateTime? _challengeAt;

  String? _pendingKind; // provision | sign | wipe | policy
  int? _pendingId;
  DateTime? _pendingSince;
  Map<String, Uint8List> _pending = {};
  TxSummary? _pendingTx;
  String _pendingPayee = 'none';
  Uint8List? _pendingLike;
  int _pendingMinutes = 0;
  int _pendingShare = 0;

  // Cooling-off requests (RAM only, like the device: a reboot restarts them).
  final List<(Uint8List, DateTime)> _cool = [];
  (int, DateTime)? _policyWait;

  /// The last transaction shown "on the device" (its serial console).
  String? lastShownTransaction;
  Timer? _pendingTimer;
  Timer? _autoPress;
  Timer? _hold;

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

  /// The pending payment goes to a lookalike address (needs a hold).
  bool get needsHold => _pendingKind == 'sign' && _pendingPayee == 'lookalike';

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

  /// Simulates a short press of the confirmation button (enough for
  /// everything but a payment to a lookalike address).
  void pressButton() {
    buttonDown();
    buttonUp();
  }

  /// Simulates holding the button long enough to sign a lookalike payment.
  void holdButton() {
    buttonDown();
    Timer(holdTime + const Duration(milliseconds: 100), buttonUp);
  }

  /// The button goes down: confirms at once, or (lookalike) starts the hold.
  void buttonDown() {
    if (_pendingKind == null) return;
    if (needsHold) {
      _hold ??= Timer(holdTime, () {
        _hold = null;
        _replySealed = true;
        _completePending();
      });
      return;
    }
    _replySealed = true; // pending requests always came in sealed
    _completePending();
  }

  /// The button comes up: a hold that has not finished is abandoned.
  void buttonUp() {
    if (_hold == null) return;
    _hold!.cancel();
    _hold = null;
    // The request timed out while the button was held: refuse it now.
    final since = _pendingSince;
    if (_pendingKind != null && since != null && DateTime.now().difference(since) >= buttonTimeout) {
      final pid = _pendingId;
      _clearPending();
      _replySealed = true;
      _error(pid, 'button_timeout');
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
    _payeesBlob = null;
    _coolMinutes = 0;
    _share = 0;
    _logCount = 0;
    _logHead = Uint8List(32);
    _cool.clear();
    _policyWait = null;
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
    _payeesBlob = hex('payees');
    _coolMinutes = m['policy'] as int? ?? 0;
    _share = m['share'] as int? ?? 0;
    final log = hex('loghead');
    if (_provisioned) {
      if (log != null) {
        _logHead = log;
        _logCount = m['logn'] as int? ?? 0;
      } else {
        _logHead = logGenesis(_walletPub!); // wallet from protocol 3
        _logCount = 0;
      }
    }
    final idPriv = hex('idpriv'), idPub = hex('idpub');
    if (idPriv != null && idPub != null) {
      _identity = P256KeyPair(idPriv, idPub);
    } else {
      _identity = p256Generate();
    }
    await _persist();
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
      if (_payeesBlob != null) 'payees': toHex(_payeesBlob!),
      'policy': _coolMinutes,
      'share': _share,
      if (_provisioned) 'logn': _logCount,
      if (_provisioned) 'loghead': toHex(_logHead),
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

  // ------------------------------------------------------------ payees --

  Uint8List _payeeKey(Uint8List unwrap) => labelledMac(unwrap, labelPayees, _secret!);

  static final Uint8List _payeeAad = Uint8List.fromList(utf8.encode(labelPayees));

  List<Uint8List> _loadPayees(Uint8List unwrap) {
    final blob = _payeesBlob;
    if (blob == null) return [];
    final k = _payeeKey(unwrap);
    try {
      final plain = aesGcm(false, k, blob.sublist(0, 12), _payeeAad, blob.sublist(12));
      final n = (plain[0] | (plain[1] << 8)).clamp(0, payeeMax);
      return [for (var i = 0; i < n; i++) plain.sublist(4 + 20 * i, 24 + 20 * i)];
    } on InvalidCipherTextException {
      return [];
    } on ArgumentError {
      return [];
    } finally {
      wipe(k);
    }
  }

  void _savePayees(Uint8List unwrap, List<Uint8List> list) {
    final plain = Uint8List(4 + payeeMax * 20);
    plain[0] = list.length & 0xff;
    plain[1] = list.length >> 8;
    for (var i = 0; i < list.length; i++) {
      plain.setAll(4 + 20 * i, list[i]);
    }
    final nonce = randomBytes(12);
    final k = _payeeKey(unwrap);
    _payeesBlob = Uint8List.fromList([...nonce, ...aesGcm(true, k, nonce, _payeeAad, plain)]);
    wipe(k);
  }

  static bool _same(Uint8List a, Uint8List b) => constantTimeEquals(a, b);

  // ------------------------------------------------------- cooling-off --

  Duration get _coolDelay => coolUnit * _coolMinutes;
  Duration get _coolWindow => coolUnit * 60;

  void _expireCooling() {
    final now = DateTime.now();
    _cool.removeWhere((e) => now.difference(e.$2) >= _coolDelay + _coolWindow);
    final p = _policyWait;
    if (p != null && now.difference(p.$2) >= _coolDelay + _coolWindow) _policyWait = null;
  }

  int _coolLeftMs(DateTime since) {
    final left = _coolDelay - DateTime.now().difference(since);
    return left.isNegative ? 0 : left.inMilliseconds;
  }

  // ----------------------------------------------------------- protocol --

  void _emit(Map<String, dynamic> msg, {bool plain = false}) {
    if (!_connected || _out.isClosed) return;
    final json = jsonEncode(msg);
    // An answer to a sealed request never goes out in clear.
    if (_replySealed && !plain && _session == null) return;
    final line = (_session != null && _replySealed && !plain) ? _session!.seal(json) : json;
    // Deliver asynchronously, like a radio would.
    scheduleMicrotask(() {
      if (!_out.isClosed) _out.add(line);
    });
  }

  void _error(int? id, String code, {int retryMs = 0, Map<String, dynamic> extra = const {}}) {
    final plain = code == 'bad_session' || code == 'need_session';
    _emit({
      if (id != null && id >= 0) 'id': id,
      'ok': false,
      'err': code,
      if (retryMs > 0) 'retryMs': retryMs,
      if (code == 'bad_proof') ...{'failures': _failures, 'maxFailures': maxFailures},
      ...extra,
    }, plain: plain);
  }

  void _cooling(int id, int retryMs, String? payee) => _error(id, 'cooling_off',
      retryMs: retryMs, extra: {'coolMin': _coolMinutes, if (payee != null) 'payee': payee});

  void _ok(int? id, [Map<String, dynamic> extra = const {}]) =>
      _emit({if (id != null && id >= 0) 'id': id, 'ok': true, ...extra});

  void _closeSession() {
    _session?.dispose();
    _session = null;
  }

  @override
  Future<void> sendLine(String line) async {
    if (!_connected) throw StateError('not connected');
    _replySealed = false; // until the line turns out to be a sealed request
    Map<String, dynamic> req;
    try {
      final d = jsonDecode(line);
      if (d is! Map<String, dynamic>) throw const FormatException();
      req = d;
    } catch (_) {
      return _error(null, 'bad_json');
    }
    if (req.containsKey('c')) {
      final s = _session;
      if (s == null) return _error(null, 'need_session');
      try {
        final inner = jsonDecode(s.open(req));
        _replySealed = true;
        if (inner is! Map<String, dynamic>) return _error(null, 'bad_json');
        return _dispatch(inner, sealed: true);
      } on SessionException {
        // The session is gone, and with it whatever it asked for: a pending
        // request is never completed (or answered in clear) outside it.
        _closeSession();
        _challenge = null;
        _clearPending();
        return _error(null, 'bad_session');
      } on FormatException {
        return _error(null, 'bad_json');
      }
    }
    return _dispatch(req, sealed: false);
  }

  Map<String, dynamic> _logJson() => {'n': _logCount, 'head': toHex(_logHead)};

  static String _shareName(int s) => s == 2 ? 'hardware' : s == 1 ? 'software' : 'none';

  Future<void> _dispatch(Map<String, dynamic> req, {required bool sealed}) async {
    final id = req['id'] is int ? req['id'] as int : -1;
    final cmd = req['cmd'] as String? ?? '';
    _expireCooling();

    if (cmd == 'info') {
      final lockedMs = _lockUntil.difference(DateTime.now()).inMilliseconds;
      final private = sealed && _session != null && _provisioned;
      return _ok(id, {
        'fw': firmware,
        'proto': ckProtocolVersion,
        'provisioned': _provisioned,
        'paired': _provisioned,
        'failures': _failures,
        'maxFailures': maxFailures,
        'lockedMs': lockedMs > 0 ? lockedMs : 0,
        'button': requireButton,
        'pending': _pendingKind != null,
        'session': _session != null,
        'display': false,
        if (private) ...{
          'coolMin': _coolMinutes,
          'share': _shareName(_share),
          'log': _logJson(),
          'cooling': [
            for (final e in _cool) {'to': '0x${toHex(e.$1)}', 'readyMs': _coolLeftMs(e.$2)},
            if (_policyWait != null)
              {'coolMin': _policyWait!.$1, 'readyMs': _coolLeftMs(_policyWait!.$2)},
          ],
        },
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
        final share = req['share'] ?? 'none';
        const shares = {'none': 0, 'software': 1, 'hardware': 2};
        if (share is! String || !shares.containsKey(share)) return _error(id, 'bad_param');
        _pending = {'auth': auth, 'unwrap': unwrap, 'key': key, 'pub': pub, 'phone': phone};
        _pendingShare = shares[share]!;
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
        return _sign(id, req, hex('unwrap', 32));
      case 'wipe':
        if (!await _checkProof(id, labelWipe, req['proof'], const [])) return;
        _failures = 0;
        await _persist();
        return _startPending('wipe', id);
      case 'policy':
        final m = req['coolMin'];
        if (m is! int || m < 0 || m > coolMaxMinutes) return _error(id, 'bad_param');
        final extra = [(m >> 24) & 0xff, (m >> 16) & 0xff, (m >> 8) & 0xff, m & 0xff];
        if (!await _checkProof(id, labelPolicy, req['proof'], extra)) return;
        _failures = 0;
        _lockUntil = DateTime.fromMillisecondsSinceEpoch(0);
        await _persist();
        if (m == _coolMinutes) {
          _policyWait = null;
          return _ok(id, {'coolMin': _coolMinutes});
        }
        if (m < _coolMinutes) {
          // Weakening the rule waits out the current delay first.
          final w = _policyWait;
          if (w == null || w.$1 != m) {
            _policyWait = (m, DateTime.now());
            return _cooling(id, _coolDelay.inMilliseconds, null);
          }
          final left = _coolLeftMs(w.$2);
          if (left > 0) return _cooling(id, left, null);
        }
        _pendingMinutes = m;
        return _startPending('policy', id);
      default:
        return _error(id, 'unknown_cmd');
    }
  }

  Future<void> _sign(int id, Map<String, dynamic> req, Uint8List? unwrap) async {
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

    // The recipient against the device's own payee list.
    final to = fromHex(summary.recipient);
    final payees = _loadPayees(unwrap);
    var payee = 'new';
    Uint8List? like;
    var best = 0;
    for (final p in payees) {
      if (_same(p, to)) {
        payee = 'known';
        like = null;
        break;
      }
      final score = lookalikeScore(to, p);
      if (score > best) {
        best = score;
        like = p;
        payee = 'lookalike';
      }
    }

    // Cooling-off for first payments to new recipients.
    if (_coolMinutes > 0 && payee != 'known') {
      final i = _cool.indexWhere((e) => _same(e.$1, to));
      if (i < 0) {
        if (_cool.length >= coolSlots) {
          _cool.sort((a, b) => a.$2.compareTo(b.$2));
          _cool.removeAt(0);
        }
        _cool.add((to, DateTime.now()));
        return _cooling(id, _coolDelay.inMilliseconds, payee);
      }
      final left = _coolLeftMs(_cool[i].$2);
      if (left > 0) return _cooling(id, left, payee);
    }

    _pending = {'unwrap': unwrap, 'hash': hash};
    _pendingTx = summary;
    _pendingPayee = payee;
    _pendingLike = like;
    lastShownTransaction = '$summary [$payee payee]';
    return _startPending('sign', id);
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
        'fw': firmware,
        'provisioned': _provisioned,
        'paired': paired,
        'display': false,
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
    _pendingSince = DateTime.now();
    if (!requireButton) {
      _completePending();
      return;
    }
    final tx = _pendingTx;
    _ok(id, {
      'pending': 'button',
      'timeoutMs': buttonTimeout.inMilliseconds,
      if (kind == 'sign' && tx != null) ...{
        'tx': tx.toJson(),
        'payee': _pendingPayee,
        if (_pendingPayee == 'lookalike') ...{
          'like': '0x${toHex(_pendingLike!)}',
          'holdMs': holdTime.inMilliseconds,
        },
      },
      if (kind == 'policy') 'coolMin': _pendingMinutes,
    });
    _pendingTimer = Timer(buttonTimeout, () {
      if (_hold != null) return; // never while the button is held down
      final pid = _pendingId;
      _clearPending();
      _replySealed = true;
      _error(pid, 'button_timeout');
    });
    if (autoPressAfter != null && !needsHold) {
      _autoPress = Timer(autoPressAfter!, pressButton);
    }
  }

  Future<void> _completePending() async {
    final kind = _pendingKind;
    final id = _pendingId;
    final p = _pending;
    final txSummary = _pendingTx;
    final payee = _pendingPayee;
    final minutes = _pendingMinutes;
    final share = _pendingShare;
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
        _payeesBlob = null;
        _coolMinutes = 0;
        _share = share;
        _logCount = 0;
        _logHead = logGenesis(_walletPub!);
        await _persist();
        wipe(p['key']);
        wipe(p['unwrap']);
        _ok(id, {'pub': toHex(_walletPub!)});
      case 'policy':
        _coolMinutes = minutes;
        _policyWait = null;
        if (minutes == 0) _cool.clear();
        await _persist();
        _ok(id, {'coolMin': minutes});
      case 'sign':
        final unwrap = p['unwrap']!;
        final key = _unwrap(unwrap);
        if (key == null) {
          wipe(unwrap);
          return _error(id, 'crypto_error');
        }
        final hash = p['hash']!;
        final sig = eth.sign(hash, key);
        wipe(key);
        // The log counts the signature before it is released.
        _logCount++;
        _logHead = logNext(_logHead, _logCount, hash);
        final to = fromHex(txSummary!.recipient);
        final payees = _loadPayees(unwrap)..removeWhere((e) => _same(e, to));
        payees.insert(0, to);
        if (payees.length > payeeMax) payees.removeLast();
        _savePayees(unwrap, payees);
        wipe(unwrap);
        _cool.removeWhere((e) => _same(e.$1, to));
        await _persist();
        _ok(id, {
          'sig': toHex([...bigIntTo32(sig.r), ...bigIntTo32(sig.s)]),
          'tx': txSummary.toJson(),
          'payee': payee,
          'log': _logJson(),
        });
    }
  }

  void _clearPending({bool wipeData = true}) {
    _pendingTimer?.cancel();
    _autoPress?.cancel();
    _hold?.cancel();
    _pendingTimer = null;
    _autoPress = null;
    _hold = null;
    _pendingKind = null;
    _pendingId = null;
    _pendingSince = null;
    _pendingTx = null;
    _pendingPayee = 'none';
    _pendingLike = null;
    _pendingMinutes = 0;
    _pendingShare = 0;
    if (wipeData) {
      for (final v in _pending.values) {
        if (!identical(v, _auth) && !identical(v, _phone)) wipe(v);
      }
    }
    _pending = {};
  }
}
