// USB cable link to a CheeseKeeper, in Chrome or Edge on a computer (Web
// Serial). The device speaks the same sealed, paired protocol as over
// Bluetooth, one JSON line each way (firmware 4.3+, "USB link" in
// cheesekeeper.ino); its log lines share the cable and are skipped.
//
// Reset lines: on a DevKit, RTS alone pulls EN low (reset) and DTR alone
// pulls GPIO0 low (download mode at the next reset). Both on, or both off,
// does neither. After opening the port both are set on, which is the
// usual state after an open anyway, and the app keeps pinging long enough
// for a board that did reset to boot and answer.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'ck_protocol.dart';
import 'serial_common.dart';
import 'serial_lines.dart';

@JS('navigator')
external _Navigator get _navigator;

extension type _Navigator._(JSObject _) implements JSObject {
  external _Serial? get serial;
}

extension type _Serial._(JSObject _) implements JSObject {
  external JSPromise<_Port> requestPort(_RequestOptions options);
  external JSPromise<JSArray<_Port>> getPorts();
}

extension type _RequestOptions._(JSObject _) implements JSObject {
  external factory _RequestOptions({JSArray<_Filter> filters});
}

extension type _Filter._(JSObject _) implements JSObject {
  external factory _Filter({int usbVendorId});
}

extension type _Port._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> open(_OpenOptions options);
  external JSPromise<JSAny?> close();
  external JSPromise<JSAny?> setSignals(_Signals signals);
  external _Readable? get readable;
  external _Writable? get writable;
  external _PortInfo getInfo();
}

extension type _OpenOptions._(JSObject _) implements JSObject {
  external factory _OpenOptions({int baudRate, int bufferSize});
}

extension type _Signals._(JSObject _) implements JSObject {
  external factory _Signals({bool dataTerminalReady, bool requestToSend});
}

extension type _PortInfo._(JSObject _) implements JSObject {
  external int? get usbVendorId;
}

extension type _Readable._(JSObject _) implements JSObject {
  external _Reader getReader();
}

extension type _Reader._(JSObject _) implements JSObject {
  external JSPromise<_Chunk> read();
  external JSPromise<JSAny?> cancel();
  external void releaseLock();
}

extension type _Chunk._(JSObject _) implements JSObject {
  external bool get done;
  external JSUint8Array? get value;
}

extension type _Writable._(JSObject _) implements JSObject {
  external _Writer getWriter();
}

extension type _Writer._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> write(JSUint8Array chunk);
  external void releaseLock();
}

/// USB-to-serial chips found on ESP32 boards: the port list shows only these.
const _vendors = {
  0x10C4: 'CP210x', // Silicon Labs: most DevKit V1 boards
  0x1A86: 'CH340 / CH9102', // WCH
  0x0403: 'FTDI',
  0x067B: 'PL2303',
  0x303A: 'ESP32 USB', // Espressif's built-in USB (S2/S3/C3/C6)
};

const _ping = '{"link":"ping"}\n';
const _close = '{"link":"close"}\n';

/// A serial port the user allowed this page to use.
class UsbPort {
  UsbPort._(this._port);
  final _Port _port;

  String get label {
    int? vendor;
    try {
      vendor = _port.getInfo().usbVendorId;
    } catch (_) {
      vendor = null;
    }
    return '${_vendors[vendor] ?? 'USB serial'} port';
  }
}

class SerialTransport implements CkTransport {
  SerialTransport._(this._port, this._writer) {
    _splitter = SerialLineReader(onLine: _onLine, onLink: _onLink);
  }

  final _Port _port;
  final _Writer _writer;
  late final SerialLineReader _splitter;
  final _lines = StreamController<String>.broadcast();
  final _done = Completer<void>();
  final _loopDone = Completer<void>();
  _Reader? _streamReader;
  Completer<LinkEvent>? _answer;
  Timer? _keepalive;
  Future<void> _writes = Future.value();
  Future<void>? _portClosed;
  bool _closed = false;

  static _Serial? get _serial {
    try {
      return _navigator.serial;
    } catch (_) {
      return null;
    }
  }

  /// Web Serial is there: Chrome or Edge on a computer, over https or localhost.
  static bool get supported => _serial != null;

  /// Opens the browser's port list. Call it straight from a tap: browsers
  /// only show the list in answer to a click. Null if the user closed it.
  static Future<UsbPort?> choose() async {
    final serial = _serial;
    if (serial == null) return null;
    try {
      final options = _RequestOptions(filters: [for (final v in _vendors.keys) _Filter(usbVendorId: v)].toJS);
      return UsbPort._(await serial.requestPort(options).toDart);
    } catch (e) {
      final text = e.toString();
      if (text.contains('NotFoundError') || text.contains('No port selected')) return null;
      throw UsbLinkException('The browser did not show its list of ports: $text');
    }
  }

  /// Ports the user allowed this page to use before.
  static Future<List<UsbPort>> granted() async {
    final serial = _serial;
    if (serial == null) return const [];
    try {
      return [for (final p in (await serial.getPorts().toDart).toDart) UsbPort._(p)];
    } catch (_) {
      return const [];
    }
  }

  /// Opens [port] and waits until a CheeseKeeper answers on it.
  static Future<SerialTransport> open(UsbPort port, {Duration answerTimeout = const Duration(seconds: 12)}) async {
    final p = port._port;
    try {
      await p.open(_OpenOptions(baudRate: 115200, bufferSize: 16384)).toDart;
    } catch (e) {
      throw UsbLinkException(e.toString().contains('InvalidStateError')
          ? 'That port is already open in this browser. Close other CheeseKeeper tabs and try again.'
          : 'That port is busy: close any serial monitor (Arduino IDE, PuTTY, another app) that has it '
              'open, then try again.');
    }
    try {
      await p.setSignals(_Signals(dataTerminalReady: true, requestToSend: true)).toDart;
    } catch (_) {
      // Some drivers have no control lines; the board then has no auto-reset either.
    }
    final writable = p.writable;
    if (writable == null) {
      try {
        await p.close().toDart;
      } catch (_) {}
      throw UsbLinkException('That port cannot be written to.');
    }
    final t = SerialTransport._(p, writable.getWriter());
    unawaited(t._readLoop());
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
  /// it boots if opening the port reset it.
  Future<void> _handshake(Duration timeout) async {
    final until = DateTime.now().add(timeout);
    while (true) {
      if (_closed) throw UsbLinkException('The USB cable was disconnected.');
      final answer = _answer = Completer<LinkEvent>();
      await _write(_ping);
      try {
        final event = await answer.future.timeout(const Duration(milliseconds: 700));
        if (event == LinkEvent.busy) {
          throw UsbLinkException('Your CheeseKeeper is connected to a phone over Bluetooth. '
              'Disconnect it there (or wait a minute), then try the cable again.');
        }
        return;
      } on TimeoutException {
        if (DateTime.now().isAfter(until)) {
          throw UsbLinkException('No CheeseKeeper answered on that port. Check it is the right one '
              '(unplug the board: the right port disappears from the list) and that the firmware is 4.3 or newer.');
        }
      } finally {
        _answer = null;
      }
    }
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
    final next = _writes.then((_) => _writer.write(bytes.toJS).toDart);
    _writes = next.then((_) {}, onError: (Object _) {});
    return next.then((_) {});
  }

  Future<void> _readLoop() async {
    var restarts = 0;
    try {
      while (!_closed && restarts < 8) {
        final readable = _port.readable;
        if (readable == null) break; // unplugged, or a fatal error
        final reader = _streamReader = readable.getReader();
        try {
          while (true) {
            final chunk = await reader.read().toDart;
            if (chunk.done) break;
            final value = chunk.value?.toDart;
            if (value != null && value.isNotEmpty) {
              _splitter.add(value);
              restarts = 0;
            }
          }
        } catch (_) {
          // A framing error or a buffer overrun leaves the port open with a
          // fresh stream; an unplugged cable does not.
        } finally {
          restarts++;
          try {
            reader.releaseLock();
          } catch (_) {}
          _streamReader = null;
        }
      }
    } finally {
      if (!_loopDone.isCompleted) _loopDone.complete();
      _end();
    }
  }

  void _end() {
    _closed = true;
    _keepalive?.cancel();
    final a = _answer;
    if (a != null && !a.isCompleted) a.completeError(UsbLinkException('The USB cable was disconnected.'));
    if (!_done.isCompleted) _done.complete();
    if (!_lines.isClosed) _lines.close();
    unawaited(_closePort());
  }

  Future<void> _closePort() => _portClosed ??= () async {
        await _loopDone.future.timeout(const Duration(seconds: 2), onTimeout: () {});
        try {
          _writer.releaseLock();
        } catch (_) {}
        try {
          await _port.close().toDart;
        } catch (_) {}
      }();

  @override
  Future<void> close({bool sayGoodbye = true}) async {
    if (!_closed) {
      _closed = true;
      _keepalive?.cancel();
      if (sayGoodbye) {
        // Ends the device's session at once instead of after its idle timeout.
        try {
          await _write(_close).timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      try {
        await _streamReader?.cancel().toDart;
      } catch (_) {}
    }
    _end();
    await _closePort();
  }
}
