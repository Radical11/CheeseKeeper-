// Bluetooth LE link to a real CheeseKeeper (ESP32), using flutter_blue_plus.
//
// GATT layout (must match firmware/cheesekeeper/ck_config.h):
//   service  4fafc201-1fb5-459e-8fcc-c5c9c331914b
//   command  beb5483e-...  write      (phone -> device)
//   response beb5483f-...  notify     (device -> phone)
// Messages are newline-terminated and may be split across several
// writes/notifications when the negotiated MTU is small.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import 'ck_protocol.dart';

class BleUnavailableException implements Exception {
  BleUnavailableException(this.message);
  final String message;
  @override
  String toString() => message;
}

class BleTransport implements CkTransport {
  BleTransport._(this.device, this._cmd, this._rsp);

  static final Guid serviceUuid = Guid('4fafc201-1fb5-459e-8fcc-c5c9c331914b');
  static final Guid cmdCharUuid = Guid('beb5483e-36e1-4688-b7f5-ea07361b26a8');
  static final Guid rspCharUuid = Guid('beb5483f-36e1-4688-b7f5-ea07361b26a8');

  final BluetoothDevice device;
  final BluetoothCharacteristic _cmd;
  final BluetoothCharacteristic _rsp;
  final _lines = StreamController<String>.broadcast();
  final _done = Completer<void>();
  final _rx = StringBuffer();
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _stateSub;
  bool _connected = true;

  @override
  Stream<String> get lines => _lines.stream;
  @override
  Future<void> get done => _done.future;
  @override
  bool get isConnected => _connected;
  @override
  String get id => device.remoteId.str;
  @override
  String get name => device.platformName.isNotEmpty ? device.platformName : 'CheeseKeeper';

  static bool get isPlatformSupported {
    if (kIsWeb) return true; // Web Bluetooth (Chrome/Edge)
    return Platform.isAndroid || Platform.isIOS || Platform.isMacOS || Platform.isLinux;
  }

  /// Requests runtime permissions and checks that Bluetooth is on.
  static Future<void> ensureReady() async {
    if (!isPlatformSupported) {
      throw BleUnavailableException('Bluetooth is not supported by this build on this platform.');
    }
    if (!kIsWeb && Platform.isAndroid) {
      final sdk = (await DeviceInfoPlugin().androidInfo).version.sdkInt;
      final perms = <Permission>[
        if (sdk >= 31) ...[Permission.bluetoothScan, Permission.bluetoothConnect],
        if (sdk <= 30) Permission.locationWhenInUse,
      ];
      final statuses = await perms.request();
      final denied = statuses.entries.where((e) => !e.value.isGranted).map((e) => e.key).toList();
      if (denied.isNotEmpty) {
        throw BleUnavailableException(
            'Bluetooth permission denied. Allow "Nearby devices"${sdk <= 30 ? ' and Location' : ''} '
            'for CheeseKeeper in Android Settings > Apps.');
      }
    }
    if (!await FlutterBluePlus.isSupported) {
      throw BleUnavailableException('This device has no Bluetooth LE.');
    }
    if (!kIsWeb && Platform.isAndroid && FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
      try {
        await FlutterBluePlus.turnOn();
      } catch (_) {}
    }
    final state = await FlutterBluePlus.adapterState
        .where((s) => s != BluetoothAdapterState.unknown)
        .first
        .timeout(const Duration(seconds: 5), onTimeout: () => FlutterBluePlus.adapterStateNow);
    if (state != BluetoothAdapterState.on) {
      throw BleUnavailableException('Turn Bluetooth on and try again.');
    }
  }

  /// Scans for CheeseKeepers (by service UUID). Emits the growing list.
  static Stream<List<ScanResult>> scan({Duration timeout = const Duration(seconds: 10)}) async* {
    await ensureReady();
    final results = <String, ScanResult>{};
    final controller = StreamController<List<ScanResult>>();
    final sub = FlutterBluePlus.onScanResults.listen((batch) {
      for (final r in batch) {
        results[r.device.remoteId.str] = r;
      }
      controller.add(results.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi)));
    });
    FlutterBluePlus.cancelWhenScanComplete(sub);
    await FlutterBluePlus.startScan(withServices: [serviceUuid], timeout: timeout);
    FlutterBluePlus.isScanning.where((s) => !s).first.then((_) => controller.close());
    yield* controller.stream;
  }

  static Future<void> stopScan() => FlutterBluePlus.stopScan();

  /// The CheeseKeepers advertising nearby, the one last seen at [remoteId]
  /// first, then by signal strength.
  ///
  /// Firmware 4.1 advertises from a fresh random address each time (and
  /// only for a minute after a BOOT press), and a browser's chooser gives a
  /// new id per visit, so the address cannot identify the wallet's device.
  /// That is safe: the session handshake requires the pinned identity key,
  /// so the caller tries these in order until one is the paired device.
  static Future<List<BluetoothDevice>> candidates(String remoteId,
      {Duration timeout = const Duration(seconds: 10)}) async {
    final found = <String, ScanResult>{};
    final done = Completer<void>();
    Timer? settle;
    final sub = scan(timeout: timeout).listen((list) {
      for (final r in list) {
        found[r.device.remoteId.str] = r;
      }
      if (kIsWeb || found.containsKey(remoteId)) {
        if (!done.isCompleted) done.complete();
      } else if (found.isNotEmpty) {
        // Give other devices a moment to show up, then go.
        settle ??= Timer(const Duration(milliseconds: 1500), () {
          if (!done.isCompleted) done.complete();
        });
      }
    }, onDone: () {
      if (!done.isCompleted) done.complete();
    }, onError: (Object _) {
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    settle?.cancel();
    await sub.cancel();
    if (FlutterBluePlus.isScanningNow) await stopScan();
    final list = found.values.toList()
      ..sort((a, b) {
        if (a.device.remoteId.str == remoteId) return -1;
        if (b.device.remoteId.str == remoteId) return 1;
        return b.rssi.compareTo(a.rssi);
      });
    return [for (final r in list) r.device];
  }

  static Future<BleTransport> connect(BluetoothDevice device) async {
    await ensureReady();
    // Several Android stacks (OnePlus / OPPO among them) drop a connection
    // started while a scan is still running: status 147
    // (GATT_CONNECTION_TIMEOUT) after a second or two. Stop scanning first,
    // let the radio settle, and retry a couple of times.
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    FlutterBluePlusException? failure;
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        await device.connect(timeout: const Duration(seconds: 15), mtu: null);
        failure = null;
        break;
      } on FlutterBluePlusException catch (e) {
        failure = e;
        try {
          await device.disconnect();
        } catch (_) {}
        if (attempt < 3) await Future<void>.delayed(Duration(milliseconds: 700 * attempt));
      }
    }
    if (failure != null) {
      throw BleUnavailableException('Could not connect to the CheeseKeeper (${failure.code ?? failure.description}). '
          'Keep it close and powered, then try again.');
    }
    try {
      if (!kIsWeb && Platform.isAndroid) {
        try {
          await device.requestMtu(247);
        } catch (_) {
          // keep the default MTU; messages are chunked anyway
        }
      }
      final services = await device.discoverServices();
      final svc = services.where((s) => s.uuid == serviceUuid).firstOrNull;
      if (svc == null) {
        throw BleUnavailableException('That device is not a CheeseKeeper (service not found).');
      }
      final cmd = svc.characteristics.where((c) => c.uuid == cmdCharUuid).firstOrNull;
      final rsp = svc.characteristics.where((c) => c.uuid == rspCharUuid).firstOrNull;
      if (cmd == null || rsp == null) {
        throw BleUnavailableException('CheeseKeeper firmware is incompatible (characteristics missing).');
      }
      final t = BleTransport._(device, cmd, rsp);
      await t._start();
      return t;
    } catch (_) {
      await device.disconnect();
      rethrow;
    }
  }

  Future<void> _start() async {
    _notifySub = _rsp.onValueReceived.listen(_onData);
    device.cancelWhenDisconnected(_notifySub!);
    if (kIsWeb) {
      // flutter_blue_plus_web enables notifications (startNotifications) but
      // never reports the CCCD write the core then waits for, so the call
      // always ends in a timeout although notifications work. Wait briefly
      // and accept that timeout; any other failure still counts.
      try {
        await _rsp.setNotifyValue(true, timeout: 1);
      } on FlutterBluePlusException catch (e) {
        if (e.code != FbpErrorCode.timeout.index) rethrow;
      }
    } else {
      await _rsp.setNotifyValue(true);
    }
    _stateSub = device.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected) _markClosed();
    });
  }

  void _onData(List<int> data) {
    _rx.write(utf8.decode(data, allowMalformed: true));
    var text = _rx.toString();
    var nl = text.indexOf('\n');
    while (nl >= 0) {
      final line = text.substring(0, nl).trim();
      if (line.isNotEmpty && !_lines.isClosed) _lines.add(line);
      text = text.substring(nl + 1);
      nl = text.indexOf('\n');
    }
    _rx
      ..clear()
      ..write(text);
  }

  @override
  Future<void> sendLine(String line) async {
    if (!_connected) throw CkDeviceException('disconnected');
    final bytes = utf8.encode('$line\n');
    final mtu = device.mtuNow;
    final chunk = (mtu - 3).clamp(20, 244);
    for (var off = 0; off < bytes.length; off += chunk) {
      final end = (off + chunk < bytes.length) ? off + chunk : bytes.length;
      await _cmd.write(bytes.sublist(off, end), withoutResponse: false);
    }
  }

  void _markClosed() {
    if (!_connected) return;
    _connected = false;
    if (!_done.isCompleted) _done.complete();
    _lines.close();
    _stateSub?.cancel();
  }

  @override
  Future<void> close() async {
    _markClosed();
    await _notifySub?.cancel();
    try {
      await device.disconnect();
    } catch (_) {}
  }
}
