// The Keeper answers touch: a tap, a tickle (three quick taps), a stroke
// (back and forth) and a hold; its hats are kept between runs.
import 'package:cheese_keeper/widgets/keeper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _host(Widget child, {bool still = false}) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: still),
        child: Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a tap is a poke, three quick taps a tickle', (tester) async {
    final plays = <KeeperPlay>[];
    var pokes = 0;
    await tester.pumpWidget(_host(Keeper(size: 160, playful: true, onPoke: () => pokes++, onPlay: plays.add)));
    final keeper = find.byType(Keeper);
    await tester.tap(keeper);
    await tester.pump(const Duration(milliseconds: 50));
    expect(pokes, 1);
    expect(plays, [KeeperPlay.poke]);

    await tester.tap(keeper);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(keeper);
    await tester.pump(const Duration(milliseconds: 50));
    expect(plays.last, KeeperPlay.tickle);
    expect(pokes, 2, reason: 'the third tap tickles instead of poking');
  });

  testWidgets('stroking it back and forth pets it; pulling once does not', (tester) async {
    final plays = <KeeperPlay>[];
    await tester.pumpWidget(_host(Keeper(size: 160, playful: true, onPlay: plays.add)));
    final at = tester.getCenter(find.byType(Keeper));

    final pull = await tester.startGesture(at);
    for (var i = 0; i < 6; i++) {
      await pull.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await pull.up();
    await tester.pump(const Duration(milliseconds: 50));
    expect(plays, isNot(contains(KeeperPlay.pet)));

    final stroke = await tester.startGesture(at);
    for (final dx in [30.0, -30, 30, -30]) {
      for (var i = 0; i < 3; i++) {
        await stroke.moveBy(Offset(dx / 3, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
    }
    await stroke.up();
    await tester.pump(const Duration(milliseconds: 50));
    expect(plays, contains(KeeperPlay.pet));
  });

  testWidgets('holding it is a hug, then onHold', (tester) async {
    final plays = <KeeperPlay>[];
    var held = 0;
    await tester.pumpWidget(_host(Keeper(size: 160, playful: true, onPlay: plays.add, onHold: () => held++)));
    await tester.longPress(find.byType(Keeper));
    await tester.pump(const Duration(milliseconds: 50));
    expect(plays, contains(KeeperPlay.hug));
    expect(held, 0, reason: 'the hug comes first');
    await tester.pump(const Duration(milliseconds: 600));
    expect(held, 1);
  });

  testWidgets('with reduced motion it still answers, and then rests', (tester) async {
    final plays = <KeeperPlay>[];
    await tester.pumpWidget(_host(Keeper(size: 160, playful: true, onPlay: plays.add), still: true));
    await tester.tap(find.byType(Keeper));
    await tester.pump(const Duration(milliseconds: 50));
    expect(plays, [KeeperPlay.poke]);
    await tester.pumpAndSettle(); // no breathing, no endless animation
  });

  testWidgets('every mood and every hat paints', (tester) async {
    for (final mood in KeeperMood.values) {
      for (final hat in [null, ...KeeperHat.values]) {
        await tester.pumpWidget(_host(Keeper(size: 120, mood: mood, hat: hat), still: true));
        expect(tester.takeException(), isNull);
      }
    }
  });

  test('hats: earned once, worn at once, kept between runs', () async {
    final closet = KeeperCloset.forTest();
    expect(await closet.earn(KeeperHat.party), isTrue);
    expect(await closet.earn(KeeperHat.party), isFalse);
    expect(closet.worn, KeeperHat.party);
    await closet.wear(KeeperHat.crown); // not earned: ignored
    expect(closet.worn, KeeperHat.party);
    await closet.earn(KeeperHat.detective);
    await closet.wear(null);

    final again = KeeperCloset.forTest();
    await again.load();
    expect(again.earned, {KeeperHat.party, KeeperHat.detective});
    expect(again.worn, isNull);
  });

  test('a damaged closet entry means no hats, not a crash', () async {
    SharedPreferences.setMockInitialValues({'ck_keeper_closet': '{"earned": [1, "nope", "crown"], "worn": "party"}'});
    final closet = KeeperCloset.forTest();
    await closet.load();
    expect(closet.earned, {KeeperHat.crown});
    expect(closet.worn, isNull, reason: 'a hat it has not earned');
  });
}
