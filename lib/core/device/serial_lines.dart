// Splits the USB serial stream into the CheeseKeeper's protocol lines.
//
// The cable carries the device's log lines too ("[ck] ..."), and after a
// reset the ESP32's boot ROM prints its own text. Protocol lines are the
// ones that start with '{'. Two of them belong to the link itself and never
// reach the protocol: {"link":"pong"} (the answer to the app's ping) and
// {"link":"busy"} (a phone is connected over Bluetooth). See
// firmware/cheesekeeper/cheesekeeper.ino, "USB link".
import 'dart:convert';
import 'dart:typed_data';

enum LinkEvent { pong, busy }

class SerialLineReader {
  SerialLineReader({required this.onLine, required this.onLink, this.maxLine = 64 * 1024});

  final void Function(String line) onLine;
  final void Function(LinkEvent event) onLink;

  /// Longer lines are not ours (the device's own are under 8 KB): dropped.
  final int maxLine;

  final _parts = <Uint8List>[];
  int _length = 0;
  bool _overflow = false;

  void add(Uint8List chunk) {
    var start = 0;
    for (var i = 0; i < chunk.length; i++) {
      if (chunk[i] != 0x0A) continue;
      _append(chunk, start, i);
      _endLine();
      start = i + 1;
    }
    _append(chunk, start, chunk.length);
  }

  void _append(Uint8List chunk, int from, int to) {
    if (to <= from || _overflow) return;
    if (_length + to - from > maxLine) {
      _overflow = true;
      _parts.clear();
      _length = 0;
      return;
    }
    _parts.add(chunk.sublist(from, to)); // a copy: the caller may reuse its buffer
    _length += to - from;
  }

  void _endLine() {
    final overflow = _overflow;
    _overflow = false;
    if (overflow) return;
    final bytes = _take();
    var start = 0, end = bytes.length;
    while (start < end && (bytes[start] == 0x0D || bytes[start] == 0x00)) {
      start++;
    }
    while (end > start && bytes[end - 1] == 0x0D) {
      end--;
    }
    if (end == start || bytes[start] != 0x7B) return; // logs, boot text, noise
    final line = utf8.decode(Uint8List.sublistView(bytes, start, end), allowMalformed: true);
    switch (line) {
      case '{"link":"pong"}':
        onLink(LinkEvent.pong);
      case '{"link":"busy"}':
        onLink(LinkEvent.busy);
      default:
        onLine(line);
    }
  }

  Uint8List _take() {
    if (_parts.length == 1) {
      final only = _parts.single;
      _parts.clear();
      _length = 0;
      return only;
    }
    final out = Uint8List(_length);
    var off = 0;
    for (final p in _parts) {
      out.setRange(off, off + p.length, p);
      off += p.length;
    }
    _parts.clear();
    _length = 0;
    return out;
  }
}
