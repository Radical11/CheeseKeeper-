// Two interchangeable CheeseKeeper "devices" for tests:
//  * FirmwareSimHarness - the real firmware core (ck_core.cpp) compiled for
//    the PC as firmware/host/build/ck_sim.exe, spoken to over stdin/stdout.
//  * DartSimHarness     - the in-app SimulatedDevice.
// The same protocol suite runs against both.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/device/simulated_device.dart';

class DeviceOptions {
  const DeviceOptions({
    this.autoButton = false,
    this.buttonTimeoutMs = 30000,
    this.maxFailures = 10,
    this.requireButton = true,
    this.fastLockout = true,
    this.screenDir,
    this.holdMs = 600,
    this.coolUnitMs = 60000,
  });
  final bool autoButton;
  final int buttonTimeoutMs;
  final int maxFailures;
  final bool requireButton;

  /// Lockout delays in milliseconds instead of seconds.
  final bool fastLockout;

  /// Firmware core only: act as if an OLED is fitted and record each frame's
  /// text in <screenDir>/screens.txt.
  final String? screenDir;

  /// Button hold that signs for a lookalike address (5000 on the device).
  final int holdMs;

  /// One cooling-off "minute" in milliseconds (tests make it short).
  final int coolUnitMs;
}

abstract class DeviceHarness {
  CkTransport get transport;
  CkClient get client;
  Future<void> pressButton();

  /// Puts the button down and keeps it there / lets it go.
  Future<void> buttonDown();
  Future<void> buttonUp();
  Future<void> holdButtonForReset();
  Future<void> reboot();
  Future<void> close();

  /// The pairing key of the phone this device was provisioned with (set by
  /// the tests after a successful provision); used by [hello] and reboot.
  P256KeyPair? pairing;

  /// Opens the encrypted session (done automatically by start/reboot).
  Future<HelloInfo> hello({Uint8List? expectIdentity}) =>
      client.hello(expectIdentity: expectIdentity, pairingKey: pairing);

  /// Sends a raw line and returns the next response line.
  Future<Map<String, dynamic>> raw(String line) async {
    final next = transport.lines.first;
    await transport.sendLine(line);
    return jsonDecode(await next.timeout(const Duration(seconds: 5))) as Map<String, dynamic>;
  }
}

// ---------------------------------------------------------- firmware core --

String get firmwareSimPath {
  final exe = Platform.isWindows ? 'ck_sim.exe' : 'ck_sim';
  return '${Directory.current.path}${Platform.pathSeparator}firmware${Platform.pathSeparator}host'
      '${Platform.pathSeparator}build${Platform.pathSeparator}$exe';
}

bool get firmwareSimAvailable => File(firmwareSimPath).existsSync();

class ProcessTransport implements CkTransport {
  ProcessTransport._(this._process) {
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_lines.add, onDone: () {
      _connected = false;
      _lines.close();
    });
    _process.stderr.drain<void>();
    _process.exitCode.then((_) {
      _connected = false;
      if (!_done.isCompleted) _done.complete();
    });
  }

  static Future<ProcessTransport> start(List<String> args) async =>
      ProcessTransport._(await Process.start(firmwareSimPath, args));

  final Process _process;
  final _lines = StreamController<String>.broadcast();
  final _done = Completer<void>();
  bool _connected = true;

  @override
  Stream<String> get lines => _lines.stream;
  @override
  Future<void> get done => _done.future;
  @override
  bool get isConnected => _connected;
  @override
  String get id => 'ck_sim';
  @override
  String get name => 'Firmware core (PC)';

  @override
  Future<void> sendLine(String line) async {
    _process.stdin.writeln(line);
    await _process.stdin.flush();
  }

  Future<void> control(String cmd) => sendLine(cmd);

  @override
  Future<void> close() async {
    try {
      _process.stdin.writeln('!quit');
      await _process.stdin.flush();
      await _process.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      _process.kill();
    }
  }
}

class FirmwareSimHarness extends DeviceHarness {
  FirmwareSimHarness._(this._t, this.client);

  static Future<FirmwareSimHarness> start(DeviceOptions o) async {
    final state = File('${Directory.systemTemp.createTempSync('ck_sim').path}/state.txt');
    final t = await ProcessTransport.start([
      '--state', state.path,
      '--button-timeout', '${o.buttonTimeoutMs}',
      '--max-failures', '${o.maxFailures}',
      if (o.autoButton) ...['--auto-button', '100'],
      if (!o.requireButton) '--no-button',
      if (o.fastLockout) '--fast-lockout',
      if (o.screenDir != null) ...['--screen-dir', o.screenDir!],
      '--hold-ms', '${o.holdMs}',
      '--cool-unit', '${o.coolUnitMs}',
    ]);
    final h = FirmwareSimHarness._(t, CkClient(t));
    await h.client.hello();
    return h;
  }

  final ProcessTransport _t;
  @override
  final CkClient client;
  @override
  CkTransport get transport => _t;
  @override
  Future<void> pressButton() => _t.control('!button');
  @override
  Future<void> buttonDown() => _t.control('!press');
  @override
  Future<void> buttonUp() => _t.control('!release');
  @override
  Future<void> holdButtonForReset() async {
    await _t.control('!hold');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  @override
  Future<void> reboot() async {
    await _t.control('!reboot');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await hello();
  }

  @override
  Future<void> close() async {
    await client.dispose();
    await _t.close();
  }
}

// ------------------------------------------------------------- Dart sim --

class DartSimHarness extends DeviceHarness {
  DartSimHarness._(this._options) {
    _device = _make();
  }

  static Future<DartSimHarness> start(DeviceOptions o) async {
    final h = DartSimHarness._(o);
    await h._device.connect();
    h._client = CkClient(h._device);
    await h._client.hello();
    return h;
  }

  final DeviceOptions _options;
  String? _state;
  late SimulatedDevice _device;
  late CkClient _client;

  SimulatedDevice _make() => SimulatedDevice(
        load: () async => _state,
        save: (s) async => _state = s,
        autoPressAfter: _options.autoButton ? const Duration(milliseconds: 100) : null,
        buttonTimeout: Duration(milliseconds: _options.buttonTimeoutMs),
        maxFailures: _options.maxFailures,
        requireButton: _options.requireButton,
        fastLockout: _options.fastLockout,
        holdTime: Duration(milliseconds: _options.holdMs),
        coolUnit: Duration(milliseconds: _options.coolUnitMs),
      );

  @override
  CkClient get client => _client;
  @override
  CkTransport get transport => _device;
  @override
  Future<void> pressButton() async => _device.pressButton();
  @override
  Future<void> buttonDown() async => _device.buttonDown();
  @override
  Future<void> buttonUp() async => _device.buttonUp();
  @override
  Future<void> holdButtonForReset() => _device.factoryReset();

  @override
  Future<void> reboot() async {
    await _client.dispose();
    await _device.close();
    _device = _make();
    await _device.connect();
    _client = CkClient(_device);
    await hello();
  }

  @override
  Future<void> close() async {
    await _client.dispose();
    await _device.close();
  }
}
