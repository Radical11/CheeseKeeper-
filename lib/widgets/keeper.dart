import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme.dart';

/// What the Keeper (the wedge of cheese that guards the wallet) is doing.
enum KeeperMood {
  /// Blinks and glances around.
  idle,

  /// Looks down at what is in front of it (a payment, a form).
  watching,

  /// Looks up and away: waiting for the device or the network.
  thinking,

  /// Eyes shut: it does not peek while you type your password.
  shy,

  /// Wide eyes: something is wrong (a lookalike address, a refusal).
  alarmed,

  /// Happy eyes and a hop: done.
  happy,

  /// Heavy lids: nothing connected, or something has to wait.
  sleepy,
}

/// The CheeseKeeper mascot: a cartoon wedge of cheese with big eyes, drawn in
/// code so it scales to any size and its eyes can follow what happens.
class Keeper extends StatefulWidget {
  const Keeper(
      {super.key, this.size = 96, this.mood = KeeperMood.idle, this.look, this.playful = false, this.onPoke});

  /// Width; the height follows from [KeeperPainter.aspect].
  final double size;
  final KeeperMood mood;

  /// Where the pupils point, -1..1 on each axis. Null: the mood decides.
  final Offset? look;

  /// A tap makes it hop.
  final bool playful;

  /// Called when it is tapped (with [playful]), after the hop starts.
  final VoidCallback? onPoke;

  @override
  State<Keeper> createState() => _KeeperState();
}

class _KeeperState extends State<Keeper> with TickerProviderStateMixin {
  late final AnimationController _blink =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 80));
  late final AnimationController _hop =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 460));
  late final AnimationController _eyes =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 280), value: 1);
  late Offset _from = _target(), _to = _from;
  Timer? _blinkTimer, _wanderTimer, _cheerTimer;
  final _rng = math.Random();
  bool _still = false;
  bool _cheering = false;

  KeeperMood get _mood => _cheering ? KeeperMood.happy : widget.mood;

  Offset get _look => Offset.lerp(_from, _to, Curves.easeOutCubic.transform(_eyes.value))!;

  Offset _target() =>
      widget.look ??
      switch (widget.mood) {
        KeeperMood.watching => const Offset(0, 0.7),
        KeeperMood.thinking => const Offset(0.75, -0.65),
        KeeperMood.sleepy => const Offset(0, 0.5),
        _ => Offset.zero,
      };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (still != _still || (_blinkTimer == null && !still)) {
      _still = still;
      _scheduleBlink();
      _scheduleWander();
    }
  }

  @override
  void didUpdateWidget(Keeper old) {
    super.didUpdateWidget(old);
    if (old.mood != widget.mood || old.look != widget.look) {
      _lookAt(_target());
      if (widget.mood == KeeperMood.happy && old.mood != KeeperMood.happy) _jump();
      _scheduleBlink();
      _scheduleWander();
    }
  }

  @override
  void dispose() {
    _blinkTimer?.cancel();
    _wanderTimer?.cancel();
    _cheerTimer?.cancel();
    _blink.dispose();
    _hop.dispose();
    _eyes.dispose();
    super.dispose();
  }

  void _lookAt(Offset to) {
    _from = _look;
    _to = to;
    if (_still) {
      _eyes.value = 1;
    } else {
      _eyes.forward(from: 0);
    }
  }

  void _jump() {
    if (!_still) _hop.forward(from: 0);
  }

  void _scheduleBlink() {
    _blinkTimer?.cancel();
    _blinkTimer = null;
    if (_still || widget.mood == KeeperMood.shy || widget.mood == KeeperMood.happy) return;
    _blinkTimer = Timer(Duration(milliseconds: 1800 + _rng.nextInt(3400)), () async {
      if (!mounted) return;
      await _blink.forward(from: 0).orCancel.catchError((_) {});
      if (!mounted) return;
      await _blink.reverse().orCancel.catchError((_) {});
      if (mounted) _scheduleBlink();
    });
  }

  static const _spots = [
    Offset.zero,
    Offset(-0.75, 0.15),
    Offset(0.75, 0.1),
    Offset(0.35, -0.55),
    Offset(-0.3, 0.65),
    Offset.zero,
  ];

  void _scheduleWander() {
    _wanderTimer?.cancel();
    _wanderTimer = null;
    if (_still || widget.mood != KeeperMood.idle || widget.look != null) return;
    _wanderTimer = Timer.periodic(Duration(milliseconds: 2400 + _rng.nextInt(1400)), (_) {
      if (mounted && !_cheering) _lookAt(_spots[_rng.nextInt(_spots.length)]);
    });
  }

  void _cheer() {
    _cheerTimer?.cancel();
    setState(() => _cheering = true);
    _jump();
    _cheerTimer = Timer(const Duration(milliseconds: 1300), () {
      if (mounted) setState(() => _cheering = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    // Align keeps the wedge's shape when a parent stretches its children
    // (dialog icons, stretched columns).
    final picture = Align(
      widthFactor: 1,
      heightFactor: 1,
      child: SizedBox(
        width: widget.size,
        height: widget.size / KeeperPainter.aspect,
        child: RepaintBoundary(
          child: AnimatedBuilder(
            animation: Listenable.merge([_blink, _hop, _eyes]),
            builder: (context, _) => CustomPaint(
              painter: KeeperPainter(mood: _mood, look: _look, blink: _blink.value, hop: _hop.value),
            ),
          ),
        ),
      ),
    );
    return ExcludeSemantics(
      child: widget.playful
          ? MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () {
                  _cheer();
                  widget.onPoke?.call();
                },
                child: picture,
              ),
            )
          : picture,
    );
  }
}

/// Paints the Keeper. Also used on its own to render the app icons.
class KeeperPainter extends CustomPainter {
  const KeeperPainter({this.mood = KeeperMood.idle, this.look = Offset.zero, this.blink = 0, this.hop = 0});

  /// Width / height.
  static const double aspect = 1.2;

  final KeeperMood mood;
  final Offset look;
  final double blink; // 0 open .. 1 shut
  final double hop; // 0..1 through one jump

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    Offset p(double x, double y) => Offset(x * w, y * h);
    final line = w * 0.03;
    final ink = Paint()
      ..color = CkColors.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = line
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final up = math.sin(math.pi * hop);

    // Shadow on the board; it shrinks while the wedge is in the air.
    canvas.drawOval(
      Rect.fromCenter(center: p(0.5, 0.95), width: w * 0.86 * (1 - 0.3 * up), height: h * 0.065 * (1 - 0.3 * up)),
      Paint()..color = Colors.black.withValues(alpha: 0.3),
    );

    canvas.save();
    canvas.translate(0, -up * h * 0.08);

    // The wedge: a sloping cut face on top, the tall front face below.
    final a = p(0.06, 0.36), b = p(0.95, 0.62), c = p(0.95, 0.92), d = p(0.06, 0.92), e = p(0.32, 0.10);
    final top = Path()
      ..moveTo(a.dx, a.dy)
      ..lineTo(e.dx, e.dy)
      ..lineTo(b.dx, b.dy)
      ..close();
    final front = Path()
      ..moveTo(a.dx, a.dy)
      ..lineTo(b.dx, b.dy)
      ..lineTo(c.dx, c.dy)
      ..lineTo(d.dx, d.dy)
      ..close();
    canvas.drawPath(top, Paint()..color = CkColors.curd);
    canvas.drawPath(front, Paint()..color = CkColors.cheddar);
    _holes(canvas, top, w, h, const [(0.42, 0.33, 0.05, 0.4), (0.62, 0.45, 0.035, 0.4), (0.30, 0.24, 0.025, 0.4)]);
    _holes(canvas, front, w, h, const [(0.68, 0.80, 0.05, 1.2), (0.86, 0.74, 0.03, 1.2), (0.56, 0.87, 0.028, 1.2)]);
    canvas.drawPath(top, ink);
    canvas.drawPath(front, ink);

    // Eyes.
    final alarmed = mood == KeeperMood.alarmed;
    final rx = w * (alarmed ? 0.093 : 0.085), ry = h * (alarmed ? 0.14 : 0.125);
    for (final center in [p(0.235, 0.60), p(0.445, 0.625)]) {
      _eye(canvas, center, rx, ry, line, ink);
    }

    // Blush when pleased or bashful.
    if (mood == KeeperMood.happy || mood == KeeperMood.shy) {
      final blush = Paint()..color = CkColors.wax.withValues(alpha: 0.35);
      canvas.drawOval(Rect.fromCenter(center: p(0.17, 0.79), width: w * 0.08, height: h * 0.045), blush);
      canvas.drawOval(Rect.fromCenter(center: p(0.52, 0.81), width: w * 0.08, height: h * 0.045), blush);
    }

    _mouth(canvas, p(0.345, 0.80), w, h, line, ink);
    canvas.restore();
  }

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

  void _eye(Canvas canvas, Offset c, double rx, double ry, double line, Paint ink) {
    final rect = Rect.fromCenter(center: c, width: 2 * rx, height: 2 * ry);
    final lineInk = Paint()
      ..color = CkColors.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = line * 0.95
      ..strokeCap = StrokeCap.round;

    if (mood == KeeperMood.happy) {
      canvas.drawPath(
        Path()
          ..moveTo(c.dx - rx * 0.85, c.dy + ry * 0.25)
          ..quadraticBezierTo(c.dx, c.dy - ry * 0.85, c.dx + rx * 0.85, c.dy + ry * 0.25),
        lineInk,
      );
      return;
    }
    final baseLid = switch (mood) {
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
        lineInk,
      );
      return;
    }

    canvas.drawOval(rect, Paint()..color = const Color(0xFFFFFDF6));
    // Pupil, kept inside the white.
    final pr = rx * (mood == KeeperMood.alarmed ? 0.3 : 0.5);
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
        lineInk,
      );
    }
    canvas.restore();
    canvas.drawOval(rect, lineInk);
  }

  void _mouth(Canvas canvas, Offset m, double w, double h, double line, Paint ink) {
    final stroke = Paint()
      ..color = CkColors.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = line * 0.85
      ..strokeCap = StrokeCap.round;
    final fill = Paint()..color = CkColors.ink;
    switch (mood) {
      case KeeperMood.happy:
        canvas.drawPath(
          Path()
            ..moveTo(m.dx - w * 0.06, m.dy - h * 0.012)
            ..quadraticBezierTo(m.dx, m.dy + h * 0.1, m.dx + w * 0.06, m.dy - h * 0.012)
            ..close(),
          fill,
        );
      case KeeperMood.alarmed:
        canvas.drawOval(Rect.fromCenter(center: m + Offset(0, h * 0.012), width: w * 0.045, height: h * 0.065), fill);
      case KeeperMood.sleepy:
        canvas.drawOval(Rect.fromCenter(center: m + Offset(0, h * 0.01), width: w * 0.028, height: h * 0.032), fill);
      case KeeperMood.thinking:
        canvas.drawLine(m + Offset(-w * 0.028, h * 0.016), m + Offset(w * 0.034, h * 0.004), stroke);
      case KeeperMood.idle || KeeperMood.watching || KeeperMood.shy:
        canvas.drawPath(
          Path()
            ..moveTo(m.dx - w * 0.04, m.dy)
            ..quadraticBezierTo(m.dx, m.dy + h * 0.045, m.dx + w * 0.04, m.dy),
          stroke,
        );
    }
  }

  @override
  bool shouldRepaint(KeeperPainter old) =>
      old.mood != mood || old.look != look || old.blink != blink || old.hop != hop;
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
        const Text('CheeseKeeper'),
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
