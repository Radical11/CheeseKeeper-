// USB cable link to a CheeseKeeper on Android (USB host / OTG), through the
// app's own driver (android/.../UsbSerial.kt: CP210x, CH340, CDC-ACM). The
// device speaks the same sealed, paired protocol as over Bluetooth, one JSON
// line each way; its log lines share the cable and are skipped. Other
// native platforms (desktop, tests) have no cable link here.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import 'ck_protocol.dart';
import 'serial_common.dart';
import 'serial_lines.dart';

const _methods = MethodChannel('io.cheesekeeper/usb');
const _events = EventChannel('io.cheesekeeper/usb/data');

const _ping = '{"link":"ping"}\n';
const _close = '{"link":"close"}\n';

/// A USB-serial chip plugged into this phone.
class UsbPort {
  UsbPort._(this._name, this._label);
  final String _name;
  final String _label;
  String get label => '$_label port';
}

class SerialTransport implements CkTransport {
  SerialTransport._();

  late final _splitter = SerialLineReader(onLine: _onLine, onLink: _onLink);
  final _lines = StreamController<String>.broadcast();
  final _done = Completer<void>();
  StreamSubscription<dynamic>? _sub;
  Completer<LinkEvent>? _answer;
  Timer? _keepalive;
  Future<void> _writes = Future.value();
  bool _closed = false;

  /// Android phones with USB host (most do, with an OTG adapter if needed).
  static bool get supported => Platform.isAndroid;

  static Future<List<UsbPort>> _list({bool grantedOnly = false}) async {
    if (!supported) return const [];
    try {
      final list = await _methods.invokeListMethod<Map<dynamic, dynamic>>('list') ?? const [];
      return [
        for (final d in list)
          if (!grantedOnly || d['granted'] == true) UsbPort._(d['name'] as String, d['label'] as String),
      ];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  /// The CheeseKeeper on the USB port. Android asks the user once for each
  /// board (when it is opened). Throws if nothing is plugged in.
  static Future<UsbPort?> choose() async {
    final ports = await _list();
    if (ports.isEmpty) {
      throw UsbLinkException('No CheeseKeeper found on the USB port. Plug it into this phone '
          'with a USB cable (through an OTG adapter if your phone needs one), then try again.');
    }
    return ports.first;
  }

  /// Boards this app may already use.
  static Future<List<UsbPort>> granted() => _list(grantedOnly: true);

  /// Opens [port] and waits until a CheeseKeeper answers on it.
  static Future<SerialTransport> open(UsbPort port, {Duration answerTimeout = const Duration(seconds: 12)}) async {
    final t = SerialTransport._();
    t._sub = _events.receiveBroadcastStream().listen(
          t._onData,
          onError: (Object _) => t._end(),
          onDone: t._end,
        );
    try {
      await _methods.invokeMethod<String>('open', {'name': port._name});
    } on PlatformException catch (e) {
      await t._sub?.cancel();
      throw UsbLinkException(switch (e.code) {
        'denied' => 'The phone did not allow the app to use the USB device. Plug it in again and tap OK '
            'when Android asks.',
        'not_found' => 'The CheeseKeeper was unplugged. Plug it in again and try again.',
        _ => 'The USB port could not be opened (${e.message}). Unplug the board, plug it in again '
            'and try again.',
      });
    }
    try {
      await t._handshake(answerTimeout);
    } catch (_) {
      await t.close(sayGoodbye: false);
      rethrow;
    }
    t._keepalive = Timer.periodic(const Duration(seconds: 20), (_) {
      t._write(_ping).catchError((Object _) {});
    });
    return t;
  }

  @override
  Stream<String> get lines => _lines.stream;
  @override
  Future<void> get done => _done.future;
  @override
  bool get isConnected => !_closed;
  @override
  String get name => 'CheeseKeeper (USB)';
  @override
  String get id => usbDeviceId;

  @override
  Future<void> sendLine(String line) {
    if (_closed) return Future.error(CkDeviceException('disconnected'));
    return _write('$line\n');
  }

  /// Pings until the device answers: at once if it was running, or after
  /// it boots if plugging it in just powered it up.
  Future<void> _handshake(Duration timeout) async {
    final until = DateTime.now().add(timeout);
    while (true) {
      if (_closed) throw UsbLinkException('The USB cable was disconnected.');
      final answer = _answer = Completer<LinkEvent>();
      await _write(_ping).catchError((Object _) {});
      try {
        final event = await answer.future.timeout(const Duration(milliseconds: 700));
        if (event == LinkEvent.busy) {
          throw UsbLinkException('Your CheeseKeeper is connected to a phone over Bluetooth. '
              'Disconnect it there (or wait a minute), then try the cable again.');
        }
        return;
      } on TimeoutException {
        if (DateTime.now().isAfter(until)) {
          throw UsbLinkException('No CheeseKeeper answered on the USB port. Check the cable carries '
              'data (some are charge-only) and that the firmware is 4.3 or newer.');
        }
      } finally {
        _answer = null;
      }
    }
  }

  void _onData(dynamic event) {
    if (event is Uint8List && event.isNotEmpty) _splitter.add(event);
  }

  void _onLine(String line) {
    if (!_lines.isClosed) _lines.add(line);
  }

  void _onLink(LinkEvent event) {
    final a = _answer;
    if (a != null && !a.isCompleted) a.complete(event);
  }

  Future<void> _write(String text) {
    final bytes = Uint8List.fromList(utf8.encode(text));
    final next = _writes.then((_) => _methods.invokeMethod<void>('write', {'data': bytes}));
    _writes = next.then((_) {}, onError: (Object _) {});
    return next.then((_) {});
  }

  void _end() {
    if (_done.isCompleted) return;
    _closed = true;
    _keepalive?.cancel();
    final a = _answer;
    if (a != null && !a.isCompleted) a.completeError(UsbLinkException('The USB cable was disconnected.'));
    _done.complete();
    if (!_lines.isClosed) _lines.close();
    unawaited(_sub?.cancel());
  }

  @override
  Future<void> close({bool sayGoodbye = true}) async {
    if (!_closed && sayGoodbye) {
      // Ends the device's session at once instead of after its idle timeout.
      try {
        await _write(_close).timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _end();
    try {
      await _methods.invokeMethod<void>('close');
    } catch (_) {}
  }
}
