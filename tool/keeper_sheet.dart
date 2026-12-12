// Draws every Keeper pose into build/keeper_sheet.png, to check the drawing:
//
//   flutter test tool/keeper_sheet.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cheese_keeper/theme.dart';
import 'package:cheese_keeper/widgets/keeper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('keeper sheet', () async {
    const cell = 220.0, w = 180.0;
    final poses = <KeeperPainter>[
      for (final m in KeeperMood.values) KeeperPainter(mood: m),
      for (final e in KeeperExpression.values.skip(1)) KeeperPainter(expression: e),
      const KeeperPainter(lean: 0.2, squash: -0.3),
      const KeeperPainter(look: Offset(-1, -0.4), particles: []),
      for (final hat in KeeperHat.values) KeeperPainter(hat: hat, mood: KeeperMood.happy),
    ];
    const cols = 6;
    final rows = (poses.length / cols).ceil();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(Rect.fromLTWH(0, 0, cols * cell, rows * cell), Paint()..color = CkColors.cellar);
    for (var i = 0; i < poses.length; i++) {
      canvas.save();
      canvas.translate((i % cols) * cell + (cell - w) / 2, (i ~/ cols) * cell + 40);
      poses[i].paint(canvas, const Size(w, w / KeeperPainter.aspect));
      canvas.restore();
    }
    final image = await recorder.endRecording().toImage((cols * cell).round(), (rows * cell).round());
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File('build/keeper_sheet.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}
