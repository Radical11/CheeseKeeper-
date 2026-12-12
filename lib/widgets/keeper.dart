// The Keeper: the wedge of cheese that guards the wallet.
//
// Drawn in code so it can move. Its eyes follow your finger (or mouse); a
// tap makes it hop, three quick taps tickle it, stroking it sideways makes
// it purr, pulling it stretches it like jelly, and a long press gets a hug.
// Left alone it breathes, glances around, waves hello and, after a while,
// dozes off. It wears hats earned by doing the safe thing (KeeperCloset).
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme.dart';

/// What the Keeper (the wedge of cheese that guards the wallet) is doing.
enum KeeperMood {
  /// Blinks and glances around.
  idle,

  /// Looks down at what is in front of it (a payment, a form).
  watching,

  /// Looks up and away, hand on chin: waiting for the device or the network.
  thinking,

  /// Hands over its eyes: it does not peek while you type your password.
  shy,

  /// Hands on its cheeks: something is wrong (a lookalike address, a refusal).
  alarmed,

  /// Arms up and a hop: done.
  happy,

  /// Heavy lids: nothing connected, or something has to wait.
  sleepy,
}

/// Faces that come from play rather than from the page's mood.
enum KeeperExpression { auto, cheer, laugh, purr, startle, hug, yawn, asleep }

/// What the Keeper just did, so a page can answer it (a speech bubble).
enum KeeperPlay { poke, tickle, pet, hug, wake, sleep }

/// Hats the Keeper earns when you do the safe thing.
enum KeeperHat {
  graduate('Graduation cap', 'Finish setting up your wallet and pass the word quiz.'),
  detective('Detective hat', 'Check a receive address on your CheeseKeeper.'),
  party('Party hat', 'Send your first payment.'),
  crown('Crown', 'Turn on cooling-off for new payees in Settings.');

  const KeeperHat(this.title, this.howTo);
  final String title;
  final String howTo;
}

/// Where the user's finger or mouse last was (global coordinates), so every
/// Keeper on screen can look at it. Fed by the app's root [Listener].
abstract final class KeeperGaze {
  static final ValueNotifier<Offset?> position = ValueNotifier(null);
  static void update(Offset global) => position.value = global;
}

/// The hats the Keeper has earned and the one it wears, kept on this phone.
class KeeperCloset extends ChangeNotifier {
  KeeperCloset._();

  /// A closet of its own, reading the same stored hats.
  @visibleForTesting
  KeeperCloset.forTest();

  static final KeeperCloset instance = KeeperCloset._();
  static const _key = 'ck_keeper_closet';

  final Set<KeeperHat> _earned = {};
  KeeperHat? _worn;
  Future<void>? _loading;

  Set<KeeperHat> get earned => Set.unmodifiable(_earned);
  KeeperHat? get worn => _worn;

  static KeeperHat? _named(Object? name) => KeeperHat.values.where((h) => h.name == name).firstOrNull;

  Future<void> load() => _loading ??= () async {
        try {
          final raw = (await SharedPreferences.getInstance()).getString(_key);
          if (raw == null) return;
          final j = jsonDecode(raw) as Map<String, dynamic>;
          _earned.addAll((j['earned'] as List<dynamic>? ?? const []).map(_named).whereType<KeeperHat>());
          final worn = _named(j['worn']);
          _worn = _earned.contains(worn) ? worn : null;
          notifyListeners();
        } catch (_) {
          // No storage here, or a damaged entry: start with no hats.
        }
      }();

  /// Adds [hat]; true if it is new (the Keeper puts it on at once).
  Future<bool> earn(KeeperHat hat) async {
    await load();
    if (!_earned.add(hat)) return false;
    _worn = hat;
    notifyListeners();
    await _save();
    return true;
  }

  /// Puts on [hat] (one already earned), or takes the hat off (null).
  Future<void> wear(KeeperHat? hat) async {
    if (hat != null && !_earned.contains(hat)) return;
    _worn = hat;
    notifyListeners();
    await _save();
  }

  Future<void> _save() async {
    try {
      await (await SharedPreferences.getInstance())
          .setString(_key, jsonEncode({'earned': [for (final h in _earned) h.name], 'worn': _worn?.name}));
    } catch (_) {}
  }
}

/// The CheeseKeeper mascot. See the top of this file for what it does.
class Keeper extends StatefulWidget {
  const Keeper({
    super.key,
    this.size = 96,
    this.mood = KeeperMood.idle,
    this.look,
    this.playful = false,
    this.onPoke,
    this.onPlay,
    this.onHold,
    this.hat,
    this.wearHat = true,
  });

  /// Width; the height follows from [KeeperPainter.aspect].
  final double size;
  final KeeperMood mood;

  /// Where the pupils point, -1..1 on each axis. Null: the mood decides
  /// (and the eyes follow the user's finger).
  final Offset? look;

  /// Answers touch (poke, tickle, stroke, pull, hold), waves hello,
  /// breathes, and falls asleep when the app is left alone.
  final bool playful;

  /// A plain tap (with [playful]).
  final VoidCallback? onPoke;

  /// Every bit of play, and falling asleep or waking up (with [playful]).
  final ValueChanged<KeeperPlay>? onPlay;

  /// A long press, just after the hug (e.g. to open the hat closet).
  final VoidCallback? onHold;

  /// A hat to wear instead of the one picked in the closet.
  final KeeperHat? hat;

  /// Wears the closet's hat (when [hat] is null).
  final bool wearHat;

  @override
  State<Keeper> createState() => _KeeperState();
}

class _KeeperState extends State<Keeper> with SingleTickerProviderStateMixin {
  static const _sleepAfter = 30.0; // seconds without anyone around
  static const _napLength = 40.0; // then the Zzz float this long, and it lies still

  static const _spots = [
    Offset.zero,
    Offset(-0.75, 0.15),
    Offset(0.75, 0.1),
    Offset(0.35, -0.55),
    Offset(-0.3, 0.65),
    Offset.zero,
  ];

  late final Ticker _ticker = createTicker(_tick);
  final _clock = Stopwatch()..start();
  final _rng = math.Random();
  Timer? _timer;
  double _t = 0, _prevT = 0;
  bool _still = false, _started = false;

  double _blink = 0, _blinkAt = -1, _nextBlink = 1.2;
  Offset _look = Offset.zero, _pointerLook = Offset.zero, _wander = Offset.zero;
  double _pointerUntil = -1, _nextWander = 2.5;

  double _squash = 0, _squashV = 0, _lean = 0, _leanV = 0, _hop = 1;
  double? _pull;
  Offset? _lh, _rh;
  bool _handsMoving = false;

  KeeperExpression _expr = KeeperExpression.auto;
  double _exprUntil = 0, _waveUntil = -1;
  bool _asleep = false, _skipTap = false;
  double _sleptAt = 0, _lastActive = 0, _nextZ = 0, _nextHeart = 0;
  final _taps = <double>[];
  final _fx = <KeeperParticle>[];

  double _dragX = 0, _sinceFlip = 0;
  int _dragDir = 0, _flips = 0;
  bool _petting = false;

  double get _now => _clock.elapsedMicroseconds / 1e6;

  @override
  void initState() {
    super.initState();
    _t = _prevT = _lastActive = _now;
    _look = _wander = _moodGaze();
    if (widget.size >= 40) KeeperGaze.position.addListener(_onGaze);
    KeeperCloset.instance.addListener(_onCloset);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (still != _still || !_started) {
      if (!_started && widget.playful && !still) _waveUntil = _now + 1.8; // hello!
      _still = still;
      _started = true;
      _kick();
    }
  }

  @override
  void didUpdateWidget(Keeper old) {
    super.didUpdateWidget(old);
    if (old.mood != widget.mood || old.look != widget.look) {
      if (widget.mood == KeeperMood.happy && old.mood != KeeperMood.happy) _jump(sparkles: true);
      if (widget.mood == KeeperMood.alarmed && old.mood != KeeperMood.alarmed && !_still) _squashV -= 3;
      _wake(quiet: true);
      _kick();
    }
  }

  @override
  void dispose() {
    KeeperGaze.position.removeListener(_onGaze);
    KeeperCloset.instance.removeListener(_onCloset);
    _timer?.cancel();
    _ticker.dispose();
    super.dispose();
  }

  void _onCloset() {
    if (mounted) setState(() {});
  }

  // ---------------------------------------------------------------- clock --

  void _kick() {
    if (!mounted) return;
    _timer?.cancel();
    _timer = null;
    if (!_ticker.isActive) {
      _t = _prevT = _now;
      _ticker.start();
    }
  }

  void _tick(Duration _) {
    _t = _now;
    final dt = (_t - _prevT).clamp(0.0, 0.05);
    _prevT = _t;
    _update(dt);
    setState(() {});
    if (!_busy) {
      _ticker.stop();
      _plan();
    }
  }

  /// It breathes while someone is around (and for a while after).
  bool get _breathing => widget.playful && !_still && _t - _lastActive < _sleepAfter + _napLength;

  bool get _busy =>
      _breathing ||
      _fx.isNotEmpty ||
      _pull != null ||
      _hop < 1 ||
      _blinkAt >= 0 ||
      _squash.abs() > 0.002 ||
      _squashV.abs() > 0.02 ||
      _lean.abs() > 0.002 ||
      _leanV.abs() > 0.02 ||
      (_expr != KeeperExpression.auto && !_asleep) ||
      _t < _waveUntil ||
      _handsMoving ||
      (_look - _gazeTarget).distance > 0.01;

  /// While the ticker rests, a timer wakes it for the next blink, glance,
  /// end of eye contact, or nap.
  void _plan() {
    _timer?.cancel();
    if (_still || !mounted) return;
    var next = _nextBlink;
    if (_wanders) next = math.min(next, _nextWander);
    if (_pointerUntil > _t) next = math.min(next, _pointerUntil);
    if (_canSleep && !_asleep) next = math.min(next, _lastActive + _sleepAfter);
    final ms = ((next - _now) * 1000).clamp(16, 60000).round();
    _timer = Timer(Duration(milliseconds: ms), _kick);
  }

  // ---------------------------------------------------------------- state --

  KeeperExpression get _face => _asleep ? KeeperExpression.asleep : _expr;
  bool get _canSleep => widget.playful && widget.mood == KeeperMood.idle && !_still;
  bool get _wanders => widget.mood == KeeperMood.idle && widget.look == null && !_asleep && !_still;
  bool get _followsPointer => widget.mood != KeeperMood.thinking && widget.mood != KeeperMood.shy;

  bool get _eyesCanBlink =>
      !_still &&
      !_asleep &&
      _expr == KeeperExpression.auto &&
      widget.mood != KeeperMood.shy &&
      widget.mood != KeeperMood.happy;

  Offset _moodGaze() => switch (widget.mood) {
        KeeperMood.watching => const Offset(0, 0.7),
        KeeperMood.thinking => const Offset(0.75, -0.65),
        KeeperMood.sleepy => const Offset(0, 0.5),
        _ => Offset.zero,
      };

  Offset get _gazeTarget {
    if (widget.look != null) return widget.look!;
    if (_asleep) return const Offset(0, 0.4);
    if (_t < _pointerUntil && _followsPointer) return _pointerLook;
    if (_wanders) return _wander;
    return _moodGaze();
  }

  void _update(double dt) {
    final t = _t;
    if (_canSleep && !_asleep && t - _lastActive > _sleepAfter) {
      _asleep = true;
      _sleptAt = t;
      _nextZ = t + 0.3;
      _expr = KeeperExpression.auto;
      _notify(KeeperPlay.sleep);
    }

    // Blinks (now and then a double blink).
    if (_blinkAt < 0 && t >= _nextBlink) {
      if (_eyesCanBlink) {
        _blinkAt = t;
      } else {
        _nextBlink = t + 2;
      }
    }
    if (_blinkAt >= 0) {
      final ph = (t - _blinkAt) / 0.17;
      _blink = ph < 0.5 ? ph * 2 : math.max(0, 2 - ph * 2);
      if (ph >= 1) {
        _blink = 0;
        _blinkAt = -1;
        _nextBlink = t + (_rng.nextDouble() < 0.2 ? 0.22 : 1.8 + _rng.nextDouble() * 3.4);
      }
    }

    // Eyes glide to the finger, to a random spot, or to what the mood says.
    if (_wanders && t >= _nextWander) {
      _wander = _spots[_rng.nextInt(_spots.length)];
      _nextWander = t + 2.2 + _rng.nextDouble() * 1.6;
    }
    _look = _still ? _gazeTarget : Offset.lerp(_look, _gazeTarget, 1 - math.exp(-dt * 14))!;

    // Squash and lean are springs: they wobble back to rest.
    if (_still) {
      _squash = _squashV = _leanV = 0;
      _lean = _pull ?? 0;
    } else {
      _squashV += (-320 * _squash - 13 * _squashV) * dt;
      _squash = (_squash + _squashV * dt).clamp(-0.6, 0.6);
      final pulled = _pull != null;
      _leanV += (-(pulled ? 520 : 240) * (_lean - (_pull ?? 0)) - (pulled ? 42 : 9) * _leanV) * dt;
      _lean = (_lean + _leanV * dt).clamp(-0.3, 0.3);
    }
    if (_hop < 1) {
      _hop = math.min(1, _hop + dt / 0.46);
      if (_hop >= 1) _squashV += 3.2; // lands with a squish
    }

    if (_expr != KeeperExpression.auto && t > _exprUntil) _expr = KeeperExpression.auto;

    // Arms glide to their pose.
    final (l, r) = KeeperPainter.handsFor(widget.mood, _face, t, waving: t < _waveUntil);
    final k = _still ? 1.0 : 1 - math.exp(-dt * 16);
    _lh = _lh == null ? l : Offset.lerp(_lh, l, k);
    _rh = _rh == null ? r : Offset.lerp(_rh, r, k);
    _handsMoving = (_lh! - l).distance > 0.002 || (_rh! - r).distance > 0.002;

    if (!_still) {
      if (_petting && t >= _nextHeart) {
        _addHeart();
        _nextHeart = t + 0.28;
      }
      if (_asleep && t - _sleptAt < _napLength && t >= _nextZ) {
        _fx.add(KeeperParticle(KeeperFx.zzz, const Offset(0.6, 0.28), const Offset(0.1, -0.17),
            life: 2.2, size: 0.8 + _rng.nextDouble() * 0.4));
        _nextZ = t + 1.2;
      }
    }
    for (final p in _fx) {
      p.age += dt;
      if (p.kind == KeeperFx.tear) p.vel += Offset(0, 2.4 * dt);
      p.pos += p.vel * dt;
    }
    _fx.removeWhere((p) => p.age >= p.life);
  }

  void _notify(KeeperPlay play) {
    final cb = widget.onPlay;
    if (cb == null) return;
    // Never during a build: the page answers with setState.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) cb(play);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _setExpr(KeeperExpression e, double seconds) {
    _expr = e;
    _exprUntil = _now + seconds;
  }

  void _jump({bool sparkles = false}) {
    if (_still) return;
    _hop = 0;
    if (!sparkles) return;
    for (var i = 0; i < 4; i++) {
      final a = -math.pi / 2 + (i - 1.5) * 0.7 + (_rng.nextDouble() - 0.5) * 0.3;
      _fx.add(KeeperParticle(KeeperFx.sparkle, Offset(0.5 + math.cos(a) * 0.42, 0.45 + math.sin(a) * 0.42),
          Offset(math.cos(a) * 0.25, math.sin(a) * 0.25),
          life: 0.7, size: 0.7 + _rng.nextDouble() * 0.5));
    }
  }

  void _addHeart({bool spread = false}) {
    if (_still) return;
    final x = 0.4 + (_rng.nextDouble() - 0.5) * (spread ? 0.6 : 0.3);
    _fx.add(KeeperParticle(KeeperFx.heart, Offset(x, 0.32),
        Offset((_rng.nextDouble() - 0.5) * 0.15, -0.34 - _rng.nextDouble() * 0.14),
        life: 1.3, size: 0.8 + _rng.nextDouble() * 0.5));
  }

  void _addTear(bool left) {
    final eye = left ? KeeperPainter.eyeL : KeeperPainter.eyeR;
    _fx.add(KeeperParticle(KeeperFx.tear, eye + Offset(left ? -0.07 : 0.07, -0.02),
        Offset((left ? -1 : 1) * (0.25 + _rng.nextDouble() * 0.25), -0.4 - _rng.nextDouble() * 0.3),
        life: 0.85, size: 0.7 + _rng.nextDouble() * 0.4));
  }

  void _wake({bool quiet = false}) {
    _lastActive = _now;
    if (!_asleep) return;
    _asleep = false;
    _fx.removeWhere((p) => p.kind == KeeperFx.zzz);
    _setExpr(quiet ? KeeperExpression.yawn : KeeperExpression.startle, quiet ? 1.2 : 0.8);
    if (!quiet) _jump();
    _notify(KeeperPlay.wake);
  }

  // ---------------------------------------------------------------- touch --

  void _onGaze() {
    final pos = KeeperGaze.position.value;
    if (pos == null || !mounted) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final d = pos - box.localToGlobal(box.size.center(Offset.zero));
    final dist = d.distance;
    _pointerLook = dist < 1 ? Offset.zero : d / dist * math.min(1.0, dist / (widget.size * 0.9));
    _pointerUntil = _now + 2.5;
    _wake(quiet: true);
    _kick();
  }

  void _tapDown(TapDownDetails _) {
    _skipTap = _asleep;
    _wake();
    if (!_still) _squashV += 3.5;
    _kick();
  }

  void _tap() {
    if (_skipTap) {
      _skipTap = false; // that tap only woke it up
      return;
    }
    final t = _now;
    _taps
      ..removeWhere((x) => t - x > 1.3)
      ..add(t);
    if (_taps.length >= 3) {
      _taps.clear();
      _setExpr(KeeperExpression.laugh, 1.9);
      HapticFeedback.mediumImpact();
      if (!_still) {
        for (var i = 0; i < 6; i++) {
          _addTear(i.isEven);
        }
      }
      _notify(KeeperPlay.tickle);
    } else {
      _setExpr(KeeperExpression.cheer, 1.1);
      _jump(sparkles: true);
      HapticFeedback.selectionClick();
      _notify(KeeperPlay.poke);
      widget.onPoke?.call();
    }
    _kick();
  }

  void _hold() {
    _wake();
    _setExpr(KeeperExpression.hug, 1.8);
    HapticFeedback.mediumImpact();
    for (var i = 0; i < 4; i++) {
      _addHeart(spread: true);
    }
    _notify(KeeperPlay.hug);
    final open = widget.onHold;
    if (open != null) {
      Future.delayed(const Duration(milliseconds: 550), () {
        if (mounted) open();
      });
    }
    _kick();
  }

  void _dragStart(DragStartDetails _) {
    _wake();
    _dragX = _sinceFlip = 0;
    _dragDir = _flips = 0;
    _petting = false;
    _pull = 0;
    _kick();
  }

  void _dragUpdate(DragUpdateDetails d) {
    final dx = d.delta.dx;
    _dragX += dx;
    _pull = (_dragX / widget.size * 0.5).clamp(-0.22, 0.22);
    final dir = dx > 0 ? 1 : (dx < 0 ? -1 : 0);
    if (dir != 0) {
      // Stroking = going back and forth, a little way each time.
      if (_dragDir != 0 && dir != _dragDir) {
        if (_sinceFlip >= widget.size * 0.06) _flips++;
        _sinceFlip = 0;
      }
      _dragDir = dir;
      _sinceFlip += dx.abs();
    }
    if (_flips >= 2) {
      if (!_petting) {
        _petting = true;
        _nextHeart = _now;
        HapticFeedback.lightImpact();
        _notify(KeeperPlay.pet);
      }
      _setExpr(KeeperExpression.purr, 0.9);
    }
    _lastActive = _now;
    _kick();
  }

  void _dragEnd(DragEndDetails d) {
    _pull = null;
    if (!_still) {
      _leanV += (d.primaryVelocity ?? 0) / widget.size * 0.35;
      if (!_petting && _lean.abs() > 0.1) _squashV -= 2.5; // boing
    }
    _petting = false;
    _kick();
  }

  @override
  Widget build(BuildContext context) {
    final hat = widget.hat ?? (widget.wearHat ? KeeperCloset.instance.worn : null);
    final picture = Align(
      // Align keeps the wedge's shape when a parent stretches its children
      // (dialog icons, stretched columns).
      widthFactor: 1,
      heightFactor: 1,
      child: SizedBox(
        width: widget.size,
        height: widget.size / KeeperPainter.aspect,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: KeeperPainter(
              mood: widget.mood,
              look: _look,
              blink: _blink,
              hop: _hop,
              squash: _squash,
              lean: _lean,
              breathe: _breathing ? math.sin(_t * (_asleep ? 1.7 : 2.6)) * (_asleep ? 1.6 : 1) : 0,
              shake: _face == KeeperExpression.laugh && !_still ? math.sin(_t * 38) : 0,
              expression: _face,
              leftHand: _lh,
              rightHand: _rh,
              hat: hat,
              particles: _fx,
              time: _t,
            ),
          ),
        ),
      ),
    );
    if (!widget.playful) return ExcludeSemantics(child: picture);
    return Semantics(
      button: true,
      label: 'The Keeper',
      hint: widget.onHold != null ? 'Tap to play, hold to pick a hat' : 'Tap to play',
      onTap: _tap,
      onLongPress: _hold,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: _tapDown,
            onTap: _tap,
            onLongPress: _hold,
            onHorizontalDragStart: _dragStart,
            onHorizontalDragUpdate: _dragUpdate,
            onHorizontalDragEnd: _dragEnd,
            child: picture,
          ),
        ),
      ),
    );
  }
}

enum KeeperFx { heart, tear, zzz, sparkle }

/// A heart, tear, Z or sparkle floating around the Keeper. Position and
/// velocity are fractions of its width and height.
class KeeperParticle {
  KeeperParticle(this.kind, this.pos, this.vel, {this.life = 1.2, this.size = 1});
  final KeeperFx kind;
  Offset pos;
  Offset vel;
  final double life;
  final double size;
  double age = 0;
}

/// Paints the Keeper. Also used on its own to render the app icons.
class KeeperPainter extends CustomPainter {
  const KeeperPainter({
    this.mood = KeeperMood.idle,
    this.look = Offset.zero,
    this.blink = 0,
    this.hop = 0,
    this.squash = 0,
    this.lean = 0,
    this.breathe = 0,
    this.shake = 0,
    this.expression = KeeperExpression.auto,
    this.leftHand,
    this.rightHand,
    this.hat,
    this.particles = const [],
    this.time = 0,
  });

  /// Width / height.
  static const double aspect = 1.2;

  /// Landmarks, as fractions of the width and height.
  static const eyeL = Offset(0.28, 0.64), eyeR = Offset(0.48, 0.675);
  static const _mouth = Offset(0.38, 0.805);
  static const _shoulderL = Offset(0.11, 0.70), _shoulderR = Offset(0.905, 0.76);

  final KeeperMood mood;
  final Offset look;
  final double blink; // 0 open .. 1 shut
  final double hop; // 0..1 through one jump
  final double squash; // + flatter and wider, - taller
  final double lean; // sideways pull: how far the top moves, in widths
  final double breathe; // -1..1
  final double shake; // -1..1, a giggle
  final KeeperExpression expression;
  final Offset? leftHand, rightHand; // null: from the mood
  final KeeperHat? hat;
  final List<KeeperParticle> particles;
  final double time;

  /// Where the hands go for a mood or a bit of play (fractions of the size).
  static (Offset, Offset) handsFor(KeeperMood mood, KeeperExpression face, double t, {bool waving = false}) {
    const restL = Offset(0.035, 0.85), restR = Offset(0.965, 0.885);
    const upL = Offset(0.035, 0.45), upR = Offset(0.965, 0.48);
    const droopL = Offset(0.05, 0.89), droopR = Offset(0.95, 0.905);
    final (l, r) = switch (face) {
      KeeperExpression.cheer || KeeperExpression.startle || KeeperExpression.yawn => (upL, upR),
      KeeperExpression.laugh => (const Offset(0.27, 0.86), const Offset(0.55, 0.875)),
      KeeperExpression.hug => (const Offset(0.60, 0.84), const Offset(0.24, 0.83)),
      KeeperExpression.purr => (restL, restR),
      KeeperExpression.asleep => (droopL, droopR),
      KeeperExpression.auto => switch (mood) {
          KeeperMood.shy => (eyeL, eyeR),
          KeeperMood.alarmed => (const Offset(0.16, 0.765), const Offset(0.60, 0.80)),
          KeeperMood.thinking => (restL, const Offset(0.43, 0.87)),
          KeeperMood.happy => (upL, upR),
          KeeperMood.sleepy => (droopL, droopR),
          _ => (restL, restR),
        },
    };
    if (waving && face == KeeperExpression.auto && mood != KeeperMood.shy && mood != KeeperMood.alarmed) {
      return (l, Offset(0.955 + 0.03 * math.sin(t * 13), 0.43 + 0.012 * math.cos(t * 13)));
    }
    return (l, r);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    Offset q(double x, double y) => Offset(x * w, y * h);
    Offset p(Offset u) => Offset(u.dx * w, u.dy * h);
    final line = w * 0.03;
    final ink = _pen(line);
    final up = math.sin(math.pi * hop.clamp(0.0, 1.0));

    // Shadow on the board; it shrinks while the wedge is in the air.
    canvas.drawOval(
      Rect.fromCenter(
          center: q(0.5, 0.955),
          width: w * 0.8 * (1 - 0.3 * up) * (1 + 0.12 * squash),
          height: h * 0.06 * (1 - 0.3 * up)),
      Paint()..color = Colors.black.withValues(alpha: 0.28),
    );

    canvas.save();
    // Hop and giggle, then squash/stretch and lean about the feet.
    canvas.translate(shake * w * 0.018, -up * h * 0.09);
    final base = q(0.5, 0.92);
    canvas.translate(base.dx, base.dy);
    canvas.transform((Matrix4.identity()..setEntry(0, 1, -lean * w / (0.75 * h))).storage);
    canvas.scale(1 + 0.13 * squash - 0.01 * breathe, 1 - 0.16 * squash + 0.018 * breathe);
    canvas.translate(-base.dx, -base.dy);

    // Feet, tucked under.
    final footInk = _pen(line * 0.85);
    for (final c in [q(0.30, 0.905), q(0.68, 0.905)]) {
      final r = Rect.fromCenter(center: c, width: w * 0.13, height: h * 0.07);
      canvas.drawOval(r, Paint()..color = CkColors.cheddarDeep);
      canvas.drawOval(r, footInk);
    }

    // The wedge: a sloping cut face on top, the tall front face below.
    final a = q(0.10, 0.40), b = q(0.92, 0.62), c = q(0.92, 0.885), d = q(0.10, 0.885), e = q(0.34, 0.15);
    final top = Path()..addPolygon([a, e, b], true);
    final front = Path()..addPolygon([a, b, c, d], true);
    canvas.drawPath(top, Paint()..color = CkColors.curd);
    canvas.drawPath(front, Paint()..color = CkColors.cheddar);
    _holes(canvas, top, w, h, const [(0.45, 0.36, 0.045, 0.4), (0.64, 0.47, 0.032, 0.4), (0.32, 0.27, 0.022, 0.4)]);
    _holes(canvas, front, w, h, const [(0.75, 0.80, 0.05, 1.2), (0.87, 0.70, 0.028, 1.2), (0.64, 0.87, 0.022, 1.2)]);
    canvas.drawPath(top, ink);
    canvas.drawPath(front, ink);

    // Face.
    final face = expression;
    final auto = face == KeeperExpression.auto;
    final alarmed = face == KeeperExpression.startle || (auto && mood == KeeperMood.alarmed);
    final cheeky = (!auto && face != KeeperExpression.startle && face != KeeperExpression.asleep) ||
        (auto && (mood == KeeperMood.happy || mood == KeeperMood.shy));
    if (cheeky) {
      final blush = Paint()..color = const Color(0xFFFF7A6B).withValues(alpha: 0.45);
      canvas.drawOval(Rect.fromCenter(center: q(0.185, 0.775), width: w * 0.08, height: h * 0.045), blush);
      canvas.drawOval(Rect.fromCenter(center: q(0.575, 0.81), width: w * 0.08, height: h * 0.045), blush);
    }
    final rx = w * (alarmed ? 0.086 : 0.077), ry = h * (alarmed ? 0.122 : 0.11);
    for (final (i, eye) in [eyeL, eyeR].indexed) {
      _eye(canvas, p(eye), rx, ry, line, alarmed: alarmed, left: i == 0);
      _brow(canvas, p(eye), rx, ry, line, alarmed: alarmed, left: i == 0);
    }
    _drawMouth(canvas, p(_mouth), w, h, line);
    if (alarmed) _drop(canvas, q(0.06, 0.50), w * 0.033, const Color(0xFF8FD3FF), outline: line * 0.7);

    // Arms, in front of the face (they cover the eyes, hug, hold the chin).
    final (dl, dr) = handsFor(mood, face, time);
    _arm(canvas, p(_shoulderL), p(leftHand ?? dl), w, line, outward: -1);
    _arm(canvas, p(_shoulderR), p(rightHand ?? dr), w, line, outward: 1);

    if (hat != null) _hat(canvas, hat!, w, h, line);
    canvas.restore();

    for (final fx in particles) {
      _particle(canvas, fx, w, h);
    }
  }

  static Paint _pen(double width) => Paint()
    ..color = CkColors.ink
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  // Holes: (x, y, radius as a fraction of the width, height/width ratio).
  void _holes(Canvas canvas, Path face, double w, double h, List<(double, double, double, double)> holes) {
    canvas.save();
    canvas.clipPath(face);
    for (final (x, y, r, squash) in holes) {
      final rect = Rect.fromCenter(center: Offset(x * w, y * h), width: 2 * r * w, height: 2 * r * w * squash);
      canvas.drawOval(rect, Paint()..color = CkColors.holeShadow);
      canvas.save();
      canvas.clipPath(Path()..addOval(rect));
      canvas.drawOval(rect.shift(Offset(rect.width * 0.16, rect.height * 0.2)), Paint()..color = CkColors.cheddarDeep);
      canvas.restore();
    }
    canvas.restore();
  }

  bool get _joyEyes =>
      expression == KeeperExpression.cheer ||
      expression == KeeperExpression.purr ||
      expression == KeeperExpression.hug ||
      (expression == KeeperExpression.auto && mood == KeeperMood.happy);

  void _eye(Canvas canvas, Offset c, double rx, double ry, double line, {required bool alarmed, required bool left}) {
    final pen = _pen(line * 0.95);
    if (_joyEyes) {
      // ^ ^
      canvas.drawPath(
          Path()
            ..moveTo(c.dx - rx * 0.85, c.dy + ry * 0.25)
            ..quadraticBezierTo(c.dx, c.dy - ry * 0.85, c.dx + rx * 0.85, c.dy + ry * 0.25),
          pen);
      return;
    }
    if (expression == KeeperExpression.laugh || expression == KeeperExpression.yawn) {
      // Squeezed shut: > <
      final dir = left ? 1.0 : -1.0;
      canvas.drawPath(
          Path()
            ..moveTo(c.dx - rx * 0.6 * dir, c.dy - ry * 0.45)
            ..lineTo(c.dx + rx * 0.6 * dir, c.dy)
            ..lineTo(c.dx - rx * 0.6 * dir, c.dy + ry * 0.45),
          pen);
      return;
    }
    final baseLid = expression == KeeperExpression.asleep
        ? 1.0
        : switch (mood) {
            KeeperMood.shy => 1.0,
            KeeperMood.sleepy => 0.55,
            KeeperMood.thinking => 0.12,
            _ => 0.0,
          };
    final lid = math.max(baseLid, blink);
    if (lid > 0.97) {
      canvas.drawPath(
          Path()
            ..moveTo(c.dx - rx * 0.85, c.dy)
            ..quadraticBezierTo(c.dx, c.dy + ry * 0.6, c.dx + rx * 0.85, c.dy),
          pen);
      return;
    }
    final rect = Rect.fromCenter(center: c, width: 2 * rx, height: 2 * ry);
    canvas.drawOval(rect, Paint()..color = const Color(0xFFFFFDF6));
    // Pupil, kept inside the white.
    final pr = rx * (alarmed ? 0.3 : 0.5);
    var l = look;
    if (l.distance > 1) l = l / l.distance;
    final pc = c + Offset(l.dx * (rx - pr - line * 0.6), l.dy * (ry - pr - line * 0.6));
    canvas.save();
    canvas.clipPath(Path()..addOval(rect));
    canvas.drawCircle(pc, pr, Paint()..color = CkColors.ink);
    canvas.drawCircle(pc + Offset(-pr * 0.35, -pr * 0.38), pr * 0.32, Paint()..color = Colors.white);
    if (lid > 0) {
      final y = rect.top + lid * rect.height;
      canvas.drawRect(Rect.fromLTRB(rect.left - 1, rect.top - 1, rect.right + 1, y), Paint()..color = CkColors.cheddar);
      canvas.drawPath(
          Path()
            ..moveTo(rect.left, y)
            ..quadraticBezierTo(c.dx, y + ry * 0.12, rect.right, y),
          pen);
    }
    canvas.restore();
    canvas.drawOval(rect, pen);
  }

  void _brow(Canvas canvas, Offset eye, double rx, double ry, double line, {required bool alarmed, required bool left}) {
    final auto = expression == KeeperExpression.auto;
    final joy = _joyEyes || expression == KeeperExpression.laugh || expression == KeeperExpression.yawn;
    final droop = expression == KeeperExpression.asleep || (auto && mood == KeeperMood.sleepy);
    final worried = alarmed || (auto && mood == KeeperMood.shy);
    final quizzical = auto && mood == KeeperMood.thinking;
    // How far the inner end (towards the nose), the outer end and the whole
    // brow are raised, as fractions of the eye's height.
    final (inner, outer, lift) = worried
        ? (0.3, -0.08, 0.12)
        : joy
            ? (0.04, 0.04, 0.16)
            : droop
                ? (-0.05, -0.25, -0.08)
                : quizzical
                    ? (left ? (0.08, 0.22, 0.2) : (-0.08, -0.08, -0.04))
                    : (0.0, 0.0, 0.0);
    final y = eye.dy - ry * (1.22 + lift);
    final dir = left ? -1.0 : 1.0; // which side the outer end is on
    final o = Offset(eye.dx + dir * rx * 0.75, y - ry * outer);
    final i = Offset(eye.dx - dir * rx * 0.55, y - ry * inner);
    final mid = Offset((o.dx + i.dx) / 2, math.min(o.dy, i.dy) - ry * (joy ? 0.16 : 0.07));
    canvas.drawPath(
        Path()
          ..moveTo(o.dx, o.dy)
          ..quadraticBezierTo(mid.dx, mid.dy, i.dx, i.dy),
        _pen(line * 0.8));
  }

  void _drawMouth(Canvas canvas, Offset m, double w, double h, double line) {
    final pen = _pen(line * 0.85);
    final fill = Paint()..color = CkColors.ink;
    void grin(double width, double depth) {
      final path = Path()
        ..moveTo(m.dx - width, m.dy - h * 0.012)
        ..quadraticBezierTo(m.dx, m.dy + depth, m.dx + width, m.dy - h * 0.012)
        ..close();
      canvas.drawPath(path, fill);
      canvas.save();
      canvas.clipPath(path);
      canvas.drawOval(Rect.fromCenter(center: m + Offset(0, depth * 0.5), width: width * 1.1, height: depth * 0.5),
          Paint()..color = const Color(0xFFFF8A8A));
      canvas.restore();
    }

    void oval(double width, double height) =>
        canvas.drawOval(Rect.fromCenter(center: m + Offset(0, h * 0.012), width: width, height: height), fill);

    void smile() => canvas.drawPath(
        Path()
          ..moveTo(m.dx - w * 0.04, m.dy)
          ..quadraticBezierTo(m.dx, m.dy + h * 0.045, m.dx + w * 0.04, m.dy),
        pen);

    switch (expression) {
      case KeeperExpression.cheer || KeeperExpression.hug:
        grin(w * 0.06, h * 0.075);
      case KeeperExpression.laugh:
        grin(w * 0.075, h * 0.095);
      case KeeperExpression.purr:
        // :3
        for (final s in [-1.0, 1.0]) {
          canvas.drawArc(Rect.fromCenter(center: m + Offset(s * w * 0.021, 0), width: w * 0.042, height: h * 0.05), 0,
              math.pi, false, pen);
        }
      case KeeperExpression.startle:
        oval(w * 0.05, h * 0.07);
      case KeeperExpression.yawn:
        oval(w * 0.07, h * 0.09);
      case KeeperExpression.asleep:
        oval(w * 0.026, h * 0.03);
      case KeeperExpression.auto:
        switch (mood) {
          case KeeperMood.happy:
            grin(w * 0.06, h * 0.075);
          case KeeperMood.alarmed:
            oval(w * 0.045, h * 0.065);
          case KeeperMood.sleepy:
            oval(w * 0.028, h * 0.032);
          case KeeperMood.thinking:
            canvas.drawLine(m + Offset(-w * 0.028, h * 0.016), m + Offset(w * 0.034, h * 0.004), pen);
          case KeeperMood.idle || KeeperMood.watching || KeeperMood.shy:
            smile();
        }
    }
  }

  /// A rubber-hose arm from [s] to [hand], bowing outwards and down, with a
  /// mitten.
  void _arm(Canvas canvas, Offset s, Offset hand, double w, double line, {required double outward}) {
    final v = hand - s;
    final len = v.distance;
    final thick = w * 0.066;
    if (len > thick * 0.3) {
      var n = Offset(-v.dy, v.dx) / len;
      if (n.dy < 0 || (n.dy == 0 && n.dx * outward < 0)) n = -n;
      final mid = s + v / 2 + n * len * 0.22;
      final path = Path()
        ..moveTo(s.dx, s.dy)
        ..quadraticBezierTo(mid.dx, mid.dy, hand.dx, hand.dy);
      canvas.drawPath(path, _pen(thick));
      canvas.drawPath(path, _pen(thick - line * 0.9)..color = CkColors.cheddar);
    }
    final r = w * 0.047;
    canvas.drawCircle(hand, r, Paint()..color = CkColors.curd);
    canvas.drawCircle(hand, r, _pen(line * 0.8));
  }

  void _drop(Canvas canvas, Offset c, double r, Color color, {double? outline}) {
    final path = Path()
      ..moveTo(c.dx, c.dy - r * 1.6)
      ..quadraticBezierTo(c.dx + r * 1.1, c.dy - r * 0.2, c.dx + r, c.dy + r * 0.2)
      ..arcToPoint(Offset(c.dx - r, c.dy + r * 0.2), radius: Radius.circular(r))
      ..quadraticBezierTo(c.dx - r * 1.1, c.dy - r * 0.2, c.dx, c.dy - r * 1.6)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
    if (outline != null) canvas.drawPath(path, _pen(outline));
  }

  void _hat(Canvas canvas, KeeperHat hat, double w, double h, double line) {
    Offset q(double x, double y) => Offset(x * w, y * h);
    final pen = _pen(line * 0.85);
    Paint fill(Color c) => Paint()..color = c;
    Path poly(List<Offset> pts) => Path()..addPolygon(pts, true);
    // Bigger than drawn below, and worn at a jaunty angle on the tip.
    final tip = q(0.34, 0.17);
    canvas.save();
    canvas.translate(tip.dx, tip.dy);
    canvas.rotate(-0.14);
    canvas.scale(1.45);
    canvas.translate(-tip.dx, -tip.dy);
    switch (hat) {
      case KeeperHat.party:
        final cone = poly([q(0.255, 0.185), q(0.37, -0.015), q(0.425, 0.185)]);
        canvas.drawPath(cone, fill(const Color(0xFF6FC3FF)));
        canvas.save();
        canvas.clipPath(cone);
        final stripe = Paint()
          ..color = const Color(0xFFFF6B8B)
          ..strokeWidth = w * 0.035
          ..style = PaintingStyle.stroke;
        for (final y in [0.06, 0.135]) {
          canvas.drawLine(q(0.2, y + 0.03), q(0.5, y - 0.03), stripe);
        }
        canvas.restore();
        canvas.drawPath(cone, pen);
        canvas.drawCircle(q(0.37, -0.015), w * 0.026, fill(CkColors.brie));
        canvas.drawCircle(q(0.37, -0.015), w * 0.026, pen);
      case KeeperHat.graduate:
        final cap = poly([q(0.27, 0.19), q(0.41, 0.19), q(0.40, 0.11), q(0.28, 0.11)]);
        canvas.drawPath(cap, fill(const Color(0xFF3B3557)));
        canvas.drawPath(cap, pen);
        final board = poly([q(0.18, 0.10), q(0.34, 0.045), q(0.50, 0.10), q(0.34, 0.155)]);
        canvas.drawPath(board, fill(const Color(0xFF4A436B)));
        canvas.drawPath(board, pen);
        final tassel = _pen(line * 0.7)..color = CkColors.cheddar;
        canvas.drawLine(q(0.34, 0.10), q(0.47, 0.11), tassel);
        canvas.drawLine(q(0.47, 0.11), q(0.47, 0.20), tassel);
        canvas.drawRect(Rect.fromCenter(center: q(0.47, 0.215), width: w * 0.022, height: h * 0.05), fill(CkColors.cheddar));
        canvas.drawCircle(q(0.34, 0.10), w * 0.014, fill(CkColors.cheddar));
      case KeeperHat.detective:
        const tweed = Color(0xFFA0703F), band = Color(0xFF6E4A28);
        for (final x in [0.215, 0.465]) {
          final brim = Rect.fromCenter(center: q(x, 0.175), width: w * 0.12, height: h * 0.055);
          canvas.drawOval(brim, fill(band));
          canvas.drawOval(brim, pen);
        }
        final dome = Path()
          ..addArc(Rect.fromCenter(center: q(0.34, 0.185), width: w * 0.22, height: h * 0.26), math.pi, math.pi)
          ..close();
        canvas.drawPath(dome, fill(tweed));
        canvas.save();
        canvas.clipPath(dome);
        final check = Paint()
          ..color = band.withValues(alpha: 0.5)
          ..strokeWidth = line * 0.5;
        for (var x = 0.25; x < 0.45; x += 0.04) {
          canvas.drawLine(q(x, 0.03), q(x, 0.2), check);
        }
        canvas.drawLine(q(0.2, 0.12), q(0.5, 0.12), check);
        canvas.restore();
        canvas.drawPath(dome, pen);
        canvas.drawCircle(q(0.34, 0.05), w * 0.016, fill(band));
      case KeeperHat.crown:
        const gold = Color(0xFFFFD54A);
        final crown = poly([
          q(0.25, 0.19),
          q(0.25, 0.08),
          q(0.295, 0.13),
          q(0.34, 0.035),
          q(0.385, 0.13),
          q(0.43, 0.08),
          q(0.43, 0.19),
        ]);
        canvas.drawPath(crown, fill(gold));
        canvas.drawPath(crown, pen);
        for (final tip in [q(0.25, 0.08), q(0.34, 0.035), q(0.43, 0.08)]) {
          canvas.drawCircle(tip, w * 0.014, fill(gold));
          canvas.drawCircle(tip, w * 0.014, _pen(line * 0.5));
        }
        canvas.drawCircle(q(0.34, 0.155), w * 0.018, fill(CkColors.wax));
        for (final x in [0.285, 0.395]) {
          canvas.drawCircle(q(x, 0.16), w * 0.012, fill(const Color(0xFF6FC3FF)));
        }
    }
    canvas.restore();
  }

  void _particle(Canvas canvas, KeeperParticle fx, double w, double h) {
    final c = Offset(fx.pos.dx * w, fx.pos.dy * h);
    final life = (fx.age / fx.life).clamp(0.0, 1.0);
    final alpha = math.min(1.0, (1 - life) / 0.4);
    switch (fx.kind) {
      case KeeperFx.heart:
        final s = w * 0.05 * fx.size * (0.6 + 0.4 * math.min(1.0, life * 4));
        final o = c + Offset(math.sin(fx.age * 7) * w * 0.01, 0);
        final path = Path()
          ..moveTo(o.dx, o.dy + s * 0.9)
          ..cubicTo(o.dx - s * 1.3, o.dy, o.dx - s * 0.7, o.dy - s * 0.9, o.dx, o.dy - s * 0.3)
          ..cubicTo(o.dx + s * 0.7, o.dy - s * 0.9, o.dx + s * 1.3, o.dy, o.dx, o.dy + s * 0.9)
          ..close();
        canvas.drawPath(path, Paint()..color = const Color(0xFFFF6B8B).withValues(alpha: alpha));
      case KeeperFx.tear:
        _drop(canvas, c, w * 0.022 * fx.size, const Color(0xFF8FD3FF).withValues(alpha: alpha));
      case KeeperFx.zzz:
        final s = w * (0.035 + 0.035 * life) * fx.size;
        canvas.drawPath(
            Path()..addPolygon([c + Offset(-s, -s), c + Offset(s, -s), c + Offset(-s, s), c + Offset(s, s)], false),
            _pen(math.max(1.2, s * 0.32))..color = CkColors.brie.withValues(alpha: alpha * 0.9));
      case KeeperFx.sparkle:
        final s = w * 0.04 * fx.size * math.sin(math.pi * life);
        final star = Path()
          ..moveTo(c.dx, c.dy - s)
          ..quadraticBezierTo(c.dx, c.dy, c.dx + s, c.dy)
          ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy + s)
          ..quadraticBezierTo(c.dx, c.dy, c.dx - s, c.dy)
          ..quadraticBezierTo(c.dx, c.dy, c.dx, c.dy - s)
          ..close();
        canvas.drawPath(star, Paint()..color = CkColors.curd.withValues(alpha: alpha));
    }
  }

  // The widget only builds a new painter when something moved.
  @override
  bool shouldRepaint(KeeperPainter old) => true;
}

/// The app-bar logo: a small, still Keeper and the name.
class Wordmark extends StatelessWidget {
  const Wordmark({super.key});

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        ExcludeSemantics(
          child: CustomPaint(size: const Size(36, 36 / KeeperPainter.aspect), painter: const KeeperPainter()),
        ),
        const SizedBox(width: 10),
        // Fades out rather than running under the app bar's actions on a
        // very narrow screen.
        const Flexible(child: Text('CheeseKeeper', overflow: TextOverflow.fade, softWrap: false)),
      ]);
}

/// Two small eyes for the device status chip: open while the CheeseKeeper is
/// connected, shut while it is not.
class KeeperEyes extends StatelessWidget {
  const KeeperEyes({super.key, required this.open, required this.color, this.size = 22});
  final bool open;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size(size, size * 0.55), painter: _EyesPainter(open, color));
}

class _EyesPainter extends CustomPainter {
  const _EyesPainter(this.open, this.color);
  final bool open;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.08
      ..strokeCap = StrokeCap.round;
    for (final cx in [w * 0.25, w * 0.75]) {
      final rect = Rect.fromCenter(center: Offset(cx, h / 2), width: w * 0.4, height: h * 0.9);
      if (open) {
        canvas.drawOval(rect, Paint()..color = color);
        canvas.drawCircle(Offset(cx, h * 0.56), w * 0.09, Paint()..color = CkColors.ink);
      } else {
        canvas.drawPath(
          Path()
            ..moveTo(rect.left + w * 0.02, h * 0.45)
            ..quadraticBezierTo(cx, h * 0.95, rect.right - w * 0.02, h * 0.45),
          stroke,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_EyesPainter old) => old.open != open || old.color != color;
}
