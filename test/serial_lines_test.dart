import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/device/serial_lines.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> lines;
  late List<LinkEvent> events;
  late SerialLineReader reader;

  Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

  setUp(() {
    lines = [];
    events = [];
    reader = SerialLineReader(onLine: lines.add, onLink: events.add, maxLine: 256);
  });

  test('keeps protocol lines, skips logs and boot text, strips CR', () {
    reader.add(b('ets Jun  8 2016 00:22:57\r\n\r\nrst:0x1 (POWERON_RESET)\r\n'));
    reader.add(b('[ck] USB link started\r\n{"ok":true,"n":1}\r\n[ck] reply sent\n{"e":"x"}\n'));
    expect(lines, ['{"ok":true,"n":1}', '{"e":"x"}']);
    expect(events, isEmpty);
  });

  test('joins a line split across chunks, even inside a UTF-8 character', () {
    final bytes = b('{"t":"Gouda café \u{1F9C0}"}\n');
    for (var i = 0; i < bytes.length; i++) {
      reader.add(Uint8List.fromList([bytes[i]]));
    }
    expect(lines, ['{"t":"Gouda café \u{1F9C0}"}']);
  });

  test('link lines become events, not protocol lines', () {
    reader.add(b('{"link":"pong"}\r\n{"link":"busy"}\n{"a":1}\n'));
    expect(events, [LinkEvent.pong, LinkEvent.busy]);
    expect(lines, ['{"a":1}']);
  });

  test('a line too long is dropped whole; the next one still works', () {
    reader.add(b('{"x":"${'a' * 200}'));
    reader.add(b('${'b' * 200}"}\n{"ok":1}\n'));
    expect(lines, ['{"ok":1}']);
  });

  test('leading CR or NUL (line noise after a reset) is ignored', () {
    reader.add(Uint8List.fromList([0, 0x0D, ...b('{"ok":2}\n')]));
    expect(lines, ['{"ok":2}']);
  });

  test('nothing is emitted before the newline', () {
    reader.add(b('{"ok":3}'));
    expect(lines, isEmpty);
    reader.add(b('\n'));
    expect(lines, ['{"ok":3}']);
  });
}
