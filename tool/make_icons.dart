// Draws the app icons (Android launcher, web favicon and PWA icons) from the
// same painter the app uses for its mascot, so they always match:
//
//   flutter test tool/make_icons.dart
//
// Not part of the normal test run (it lives outside test/).
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cheese_keeper/theme.dart';
import 'package:cheese_keeper/widgets/keeper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// [fill]: how much of the icon's width the wedge takes.
/// [rounded]: a rounded square on a transparent corner, or full bleed.
Future<void> _icon(String path, int px, {double fill = 0.78, bool rounded = true}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final s = px.toDouble();
  final bg = Paint()..color = CkColors.cellar;
  if (rounded) {
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, s, s), Radius.circular(s * 0.22)), bg);
  } else {
    canvas.drawRect(Rect.fromLTWH(0, 0, s, s), bg);
  }
  final w = s * fill, h = w / KeeperPainter.aspect;
  canvas.save();
  canvas.translate((s - w) / 2, (s - h) / 2 + s * 0.02);
  const KeeperPainter(look: Offset(0.3, -0.1)).paint(canvas, Size(w, h));
  canvas.restore();
  final image = await recorder.endRecording().toImage(px, px);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  File(path).writeAsBytesSync(png!.buffer.asUint8List());
}

void main() {
  test('render icons', () async {
    const android = {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192};
    for (final e in android.entries) {
      await _icon('android/app/src/main/res/mipmap-${e.key}/ic_launcher.png', e.value);
    }
    await _icon('web/favicon.png', 64, fill: 0.9);
    await _icon('web/icons/Icon-192.png', 192);
    await _icon('web/icons/Icon-512.png', 512);
    // Maskable icons: full bleed, wedge inside the central safe zone.
    await _icon('web/icons/Icon-maskable-192.png', 192, fill: 0.6, rounded: false);
    await _icon('web/icons/Icon-maskable-512.png', 512, fill: 0.6, rounded: false);
  });
}
