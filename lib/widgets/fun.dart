import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import 'keeper.dart';

// The app's playful bits, shared with the device's colour screen: the Keeper
// talks in speech bubbles and cheese crumbs fly when something worked.

/// A burst of cheese crumbs from [origin] (global coordinates; a bit above
/// the middle of the screen when null) and a short buzz: "it worked!".
/// With reduced motion only the buzz.
void celebrate(BuildContext context, {Offset? origin}) {
  HapticFeedback.mediumImpact();
  if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return;
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  final size = MediaQuery.sizeOf(context);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _CrumbBurst(
      origin: origin ?? Offset(size.width / 2, size.height * 0.38),
      onDone: () => entry.remove(),
    ),
  );
  overlay.insert(entry);
}

class _Crumb {
  _Crumb(math.Random r)
      : angle = -math.pi / 2 + (r.nextDouble() - 0.5) * math.pi * 1.1,
        speed = 420 + r.nextDouble() * 520,
        spin = (r.nextDouble() - 0.5) * 14,
        size = 5 + r.nextDouble() * 7,
        delay = r.nextDouble() * 0.12,
        shape = r.nextInt(3),
        color = _colors[r.nextInt(_colors.length)];

  static const _colors = [CkColors.cheddar, CkColors.curd, CkColors.cheddarDeep, CkColors.brie, CkColors.chive];

  final double angle, speed, spin, size, delay;
  final int shape; // 0 wedge, 1 crumb, 2 hole
  final Color color;
}

class _CrumbBurst extends StatefulWidget {
  const _CrumbBurst({required this.origin, required this.onDone});
  final Offset origin;
  final VoidCallback onDone;

  @override
  State<_CrumbBurst> createState() => _CrumbBurstState();
}

class _CrumbBurstState extends State<_CrumbBurst> with SingleTickerProviderStateMixin {
  static const _seconds = 1.5;
  late final AnimationController _t = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  )
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) widget.onDone();
    })
    ..forward();
  final _crumbs = List.generate(40, (_) => _Crumb(_rng));
  static final _rng = math.Random();

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            size: Size.infinite,
            painter: _CrumbPainter(_t, widget.origin, _crumbs, _seconds),
          ),
        ),
      );
}

class _CrumbPainter extends CustomPainter {
  _CrumbPainter(this.t, this.origin, this.crumbs, this.seconds) : super(repaint: t);
  final Animation<double> t;
  final Offset origin;
  final List<_Crumb> crumbs;
  final double seconds;

  static const _gravity = 1500.0;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    for (final c in crumbs) {
      final s = t.value * seconds - c.delay;
      if (s <= 0) continue;
      final pos = origin +
          Offset(math.cos(c.angle) * c.speed * s, math.sin(c.angle) * c.speed * s + 0.5 * _gravity * s * s);
      if (pos.dy > size.height + 20) continue;
      final fade = (1 - (t.value - 0.7) / 0.3).clamp(0.0, 1.0);
      paint.color = c.color.withValues(alpha: fade);
      canvas.save();
      canvas.translate(pos.dx, pos.dy);
      canvas.rotate(c.spin * s);
      switch (c.shape) {
        case 0: // a tiny wedge
          canvas.drawPath(
              Path()
                ..moveTo(-c.size, c.size * 0.6)
                ..lineTo(c.size, c.size * 0.6)
                ..lineTo(c.size * 0.2, -c.size * 0.7)
                ..close(),
              paint);
        case 1:
          canvas.drawRRect(
              RRect.fromRectAndRadius(
                  Rect.fromCenter(center: Offset.zero, width: c.size * 1.3, height: c.size * 0.8),
                  Radius.circular(c.size * 0.3)),
              paint);
        default: // a slice with a hole in it
          canvas.drawCircle(Offset.zero, c.size * 0.7, paint);
          canvas.drawCircle(Offset(c.size * 0.15, -c.size * 0.1), c.size * 0.28,
              Paint()..color = CkColors.holeShadow.withValues(alpha: fade));
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_CrumbPainter old) => false; // repaints with the animation
}

/// Presses in a little under the finger, like a soft cheese.
class Squishy extends StatefulWidget {
  const Squishy({super.key, required this.child, this.scale = 0.95});
  final Widget child;
  final double scale;

  @override
  State<Squishy> createState() => _SquishyState();
}

class _SquishyState extends State<Squishy> {
  bool _down = false;

  void _set(bool down) {
    if (down == _down) return;
    if (down) HapticFeedback.selectionClick();
    setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _down && !still ? widget.scale : 1,
        duration: Duration(milliseconds: _down ? 70 : 160),
        curve: _down ? Curves.easeOut : Curves.elasticOut,
        child: widget.child,
      ),
    );
  }
}

/// How a speech bubble looks: plain talk, or a warning.
enum BubbleTone { plain, warn, good }

/// A speech bubble with its tail towards the speaker, on [tailSide].
class SpeechBubble extends StatelessWidget {
  const SpeechBubble(this.text, {super.key, this.tone = BubbleTone.plain, this.tailSide = AxisDirection.left});
  final String text;
  final BubbleTone tone;
  final AxisDirection tailSide;

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (tone) {
      BubbleTone.plain => (CkColors.brie, CkColors.ink),
      BubbleTone.warn => (CkColors.wax, CkColors.brie),
      BubbleTone.good => (CkColors.chive, CkColors.ink),
    };
    return CustomPaint(
      painter: _BubblePainter(bg, tailSide),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          tailSide == AxisDirection.left ? 22 : 14,
          tailSide == AxisDirection.up ? 18 : 10,
          tailSide == AxisDirection.right ? 22 : 14,
          tailSide == AxisDirection.down ? 18 : 10,
        ),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          transitionBuilder: (child, a) => FadeTransition(
            opacity: a,
            child: ScaleTransition(scale: Tween(begin: 0.92, end: 1.0).animate(a), child: child),
          ),
          layoutBuilder: (current, previous) =>
              Stack(alignment: Alignment.centerLeft, children: [...previous, if (current != null) current]),
          child: Text(
            text,
            key: ValueKey(text),
            style: TextStyle(color: fg, fontSize: 14.5, height: 1.35, fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

class _BubblePainter extends CustomPainter {
  _BubblePainter(this.color, this.side);
  final Color color;
  final AxisDirection side;

  @override
  void paint(Canvas canvas, Size size) {
    const tail = 9.0, r = 16.0;
    final body = switch (side) {
      AxisDirection.left => Rect.fromLTRB(tail, 0, size.width, size.height),
      AxisDirection.right => Rect.fromLTRB(0, 0, size.width - tail, size.height),
      AxisDirection.down => Rect.fromLTRB(0, 0, size.width, size.height - tail),
      AxisDirection.up => Rect.fromLTRB(0, tail, size.width, size.height),
    };
    final path = Path()..addRRect(RRect.fromRectAndRadius(body, const Radius.circular(r)));
    final y = size.height - 14;
    switch (side) {
      case AxisDirection.left:
        path.addPath(
            Path()
              ..moveTo(tail + 1, y - 12)
              ..quadraticBezierTo(tail - 2, y + 4, 0, y + 10)
              ..quadraticBezierTo(tail + 8, y + 8, tail + 14, y + 1)
              ..close(),
            Offset.zero);
      case AxisDirection.right:
        final w = size.width;
        path.addPath(
            Path()
              ..moveTo(w - tail - 1, y - 12)
              ..quadraticBezierTo(w - tail + 2, y + 4, w, y + 10)
              ..quadraticBezierTo(w - tail - 8, y + 8, w - tail - 14, y + 1)
              ..close(),
            Offset.zero);
      case AxisDirection.down:
        final x = size.width * 0.3, h = size.height;
        path.addPath(
            Path()
              ..moveTo(x - 10, h - tail - 1)
              ..lineTo(x - 2, h)
              ..lineTo(x + 8, h - tail - 1)
              ..close(),
            Offset.zero);
      case AxisDirection.up:
        final x = size.width / 2;
        path.addPath(
            Path()
              ..moveTo(x - 10, tail + 1)
              ..lineTo(x, 0)
              ..lineTo(x + 10, tail + 1)
              ..close(),
            Offset.zero);
    }
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BubblePainter old) => old.color != color || old.side != side;
}

/// The Keeper with something to say. Poking it makes it hop and calls
/// [onPoke] (to say something else).
class KeeperSays extends StatelessWidget {
  const KeeperSays(
    this.text, {
    super.key,
    this.mood = KeeperMood.idle,
    this.size = 68,
    this.tone = BubbleTone.plain,
    this.onPoke,
  });

  final String text;
  final KeeperMood mood;
  final double size;
  final BubbleTone tone;
  final VoidCallback? onPoke;

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'The Keeper says: $text',
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Keeper(size: size, mood: mood, playful: true, onPoke: onPoke),
          const SizedBox(width: 6),
          Flexible(child: ExcludeSemantics(child: SpeechBubble(text, tone: tone))),
        ]),
      );
}

/// "Good morning!" and so on, for the time of day.
String greeting([DateTime? at]) {
  final h = (at ?? DateTime.now()).hour;
  if (h < 5) return 'Up late?';
  if (h < 12) return 'Good morning!';
  if (h < 17) return 'Good afternoon!';
  if (h < 22) return 'Good evening!';
  return 'Up late?';
}

/// What the Keeper says when poked on the home screen: a tip or a pun.
const keeperTips = [
  'Your key lives on the device, not here.',
  'Odd amount on the device? Just say no.',
  'New payee? Check every group of four.',
  'Huge fee? The device turns red. Hold to go.',
  'Gouda news: no device, no spending.',
  'Lost your phone? Your 12 words fix it.',
  'Pull down to refresh.',
  'Hehe, that tickles!',
  'Brie-lliant. All safe.',
];

/// A cheese bar that fills up: how far along a flow is.
class CheeseProgress extends StatelessWidget {
  const CheeseProgress({super.key, required this.value, this.height = 6});
  final double value;
  final double height;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(end: value.clamp(0.0, 1.0)),
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutBack,
        builder: (context, v, _) => CustomPaint(
          size: Size.fromHeight(height),
          painter: _CheeseBarPainter(v),
        ),
      );
}

class _CheeseBarPainter extends CustomPainter {
  _CheeseBarPainter(this.value);
  final double value;

  @override
  void paint(Canvas canvas, Size size) {
    final h = size.height;
    canvas.drawRect(Offset.zero & size, Paint()..color = CkColors.rindHigh);
    final w = size.width * value.clamp(0.0, 1.0);
    if (w <= 0) return;
    canvas.drawRRect(
        RRect.fromRectAndCorners(Rect.fromLTWH(0, 0, w, h),
            topRight: Radius.circular(h / 2), bottomRight: Radius.circular(h / 2)),
        Paint()..color = CkColors.cheddar);
    // Holes, fixed along the bar: they appear as the cheese reaches them.
    final hole = Paint()..color = CkColors.cheddarDeep;
    var i = 0;
    for (var x = 18.0; x < w - h; x += 37, i++) {
      canvas.drawOval(
          Rect.fromCenter(center: Offset(x, h * (i.isOdd ? 0.38 : 0.62)), width: h * 0.9, height: h * 0.5),
          hole);
    }
  }

  @override
  bool shouldRepaint(_CheeseBarPainter old) => old.value != value;
}

/// What the Keeper says when it is played with (null: let the page decide).
String? keeperPlayLine(KeeperPlay play) => switch (play) {
      KeeperPlay.poke => null,
      KeeperPlay.tickle => 'Hehe! Stop, stop, that tickles!',
      KeeperPlay.pet => 'Mmm… purrr. More of that, please.',
      KeeperPlay.hug => 'Aww, a hug! Want to try on a hat?',
      KeeperPlay.sleep => 'Zzz… poke me if you need me.',
      KeeperPlay.wake => "Huh? I'm up! I was guarding. With my eyes closed.",
    };

/// For a page whose Keeper answers play with a line in its speech bubble
/// ([keeperSaid], for four seconds; "Zzz" until it wakes up).
mixin KeeperChatter<T extends StatefulWidget> on State<T> {
  String? keeperSaid;
  Timer? _saidTimer;

  void onKeeperPlay(KeeperPlay play) {
    final line = keeperPlayLine(play);
    if (line == null || !mounted) return;
    _saidTimer?.cancel();
    setState(() => keeperSaid = line);
    if (play == KeeperPlay.sleep) return;
    _saidTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => keeperSaid = null);
    });
  }

  /// Forgets the line (call inside setState).
  void hushKeeper() {
    _saidTimer?.cancel();
    keeperSaid = null;
  }

  @override
  void dispose() {
    _saidTimer?.cancel();
    super.dispose();
  }
}

/// Gives the Keeper [hat] for doing the safe thing; says so if it is new.
Future<void> awardHat(BuildContext context, KeeperHat hat) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (!await KeeperCloset.instance.earn(hat)) return;
  messenger?.showSnackBar(SnackBar(
    content: Text('New hat! The Keeper earned a ${hat.title.toLowerCase()}. '
        'Hold the Keeper on the home screen to change hats.'),
  ));
}

/// The hat closet: try on the hats earned so far, see how to earn the rest.
Future<void> showKeeperCloset(BuildContext context) {
  KeeperCloset.instance.load();
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    backgroundColor: CkColors.rind,
    builder: (context) => ListenableBuilder(
      listenable: KeeperCloset.instance,
      builder: (context, _) {
        final closet = KeeperCloset.instance;
        final theme = Theme.of(context);
        final count = closet.earned.length;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Padding(
                padding: EdgeInsets.only(top: 18, bottom: 4),
                child: Keeper(size: 132, mood: KeeperMood.happy, playful: true),
              ),
              Text('Hat closet', style: theme.textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                count == 0
                    ? 'No hats yet. Do the safe thing and the Keeper earns one.'
                    : '$count of ${KeeperHat.values.length} hats earned. Tap one to wear it.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: CkColors.parchment),
              ),
              const SizedBox(height: 16),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.25,
                children: [
                  for (final hat in KeeperHat.values) _HatTile(hat: hat, closet: closet),
                ],
              ),
              if (closet.worn != null)
                TextButton(onPressed: () => closet.wear(null), child: const Text('Take the hat off')),
            ]),
          ),
        );
      },
    ),
  );
}

class _HatTile extends StatelessWidget {
  const _HatTile({required this.hat, required this.closet});
  final KeeperHat hat;
  final KeeperCloset closet;

  @override
  Widget build(BuildContext context) {
    final have = closet.earned.contains(hat);
    final on = closet.worn == hat;
    return Semantics(
      button: have,
      selected: on,
      label: have ? hat.title : '${hat.title}, locked. ${hat.howTo}',
      child: Material(
        color: on ? CkColors.cheddar.withValues(alpha: 0.16) : CkColors.rindHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: on ? CkColors.cheddar : CkColors.rindEdge, width: on ? 2 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: have ? () => closet.wear(on ? null : hat) : null,
          child: ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Opacity(
                  opacity: have ? 1 : 0.3,
                  child: Keeper(size: 64, hat: hat, mood: on ? KeeperMood.happy : KeeperMood.idle),
                ),
                const SizedBox(height: 6),
                Text(
                  have ? hat.title : hat.howTo,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: have ? 14 : 12,
                    height: 1.25,
                    fontWeight: have ? FontWeight.w700 : FontWeight.w500,
                    color: have ? CkColors.brie : CkColors.parchment,
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
