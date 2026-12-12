// Owns the connection to the CheeseKeeper (real over Bluetooth or a USB
// cable, or the debug-only simulator) and exposes it to the UI.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../crypto/ck_crypto.dart' show P256KeyPair;
import 'ble_transport.dart';
import 'ck_protocol.dart';
import 'serial_transport.dart';
import 'simulated_device.dart';

enum DeviceLinkState { disconnected, connecting, connected }

class DeviceManager extends ChangeNotifier {
  static const _simStateKey = 'ck_sim_device_state';

  /// The simulator gives no hardware protection, so it is offered only in
  /// debug builds, or in a demo build made with
  /// --dart-define=CK_ALLOW_SIMULATOR=true.
  static bool simulatorAllowed = kDebugMode || const bool.fromEnvironment('CK_ALLOW_SIMULATOR');

  CkTransport? _transport;
  CkClient? _client;
  DeviceInfo? _info;
  HelloInfo? _hello;
  DeviceLinkState _state = DeviceLinkState.disconnected;
  String? _error;

  DeviceLinkState get state => _state;
  bool get isConnected => _state == DeviceLinkState.connected && (_transport?.isConnected ?? false);
  DeviceInfo? get info => _info;

  /// Identity of the connected device (from the encrypted-session handshake).
  HelloInfo? get hello => _hello;
  String? get error => _error;
  String? get deviceId => _transport?.id;
  String? get deviceName => _transport?.name;
  bool get isSimulator => _transport is SimulatedDevice;
  bool get isUsb => _transport is SerialTransport;
  SimulatedDevice? get simulator => _transport is SimulatedDevice ? _transport as SimulatedDevice : null;

  CkClient get client {
    final c = _client;
    if (c == null || !isConnected) throw CkDeviceException('disconnected');
    return c;
  }

  Future<DeviceInfo> connectSimulator() => _connect(_openSimulator);

  /// Connects over the USB cable, to the port [SerialTransport.choose]
  /// gave: how a device is paired (setup). Once paired, [connectSaved]
  /// reaches it over Bluetooth only.
  Future<DeviceInfo> connectUsb(UsbPort port) => _connect(() => SerialTransport.open(port));

  /// Makes sure we have an encrypted session with the device a wallet was
  /// paired with, reconnecting if needed. [identity] is the key pinned at
  /// pairing: any other device is refused (`wrong_device`). [pairing] is
  /// this phone's pairing key, without which the device opens no session.
  Future<DeviceInfo> connectSaved(String deviceId, Uint8List identity, P256KeyPair pairing) async {
    final c = _client;
    // Paired over the cable, used over Bluetooth: a cable link left from
    // setup is not reused. The pinned identity key says which device it is.
    if (isUsb) await disconnect();
    if (isConnected && c != null && c.hasSession && _hello != null && listEquals(_hello!.identity, identity)) {
      try {
        return await refreshInfo();
      } on CkDeviceException {
        // session went stale: reconnect below
      }
    }
    if (deviceId == SimulatedDevice.simulatorId) {
      if (!simulatorAllowed) {
        throw CkDeviceException('simulator_disabled');
      }
      return _connect(_openSimulator, pin: identity, pairing: pairing);
    }
    final devices = await BleTransport.candidates(deviceId);
    if (devices.isEmpty) {
      throw BleUnavailableException('Your CheeseKeeper was not found. Tap its screen or press BOOT '
          '(it shows itself over Bluetooth for a minute), keep it nearby, and try again.');
    }
    // Its address changes every time it advertises: the pinned identity key
    // is what proves which one is ours (`wrong_device` for any other).
    CkDeviceException? wrong;
    for (final device in devices) {
      try {
        return await _connect(() => BleTransport.connect(device), pin: identity, pairing: pairing);
      } on CkDeviceException catch (e) {
        if (e.code != 'wrong_device') rethrow;
        wrong = e;
      }
    }
    throw wrong!;
  }

  Future<CkTransport> _openSimulator() async {
    final prefs = await SharedPreferences.getInstance();
    final sim = SimulatedDevice(
      load: () async => prefs.getString(_simStateKey),
      save: (s) => prefs.setString(_simStateKey, s),
      // The setup screen shows the simulator's "screen", so it can create
      // the wallet the way a real device with a display does.
      seedGen: true,
    );
    await sim.connect();
    return sim;
  }

  Future<DeviceInfo> _connect(Future<CkTransport> Function() open,
      {Uint8List? pin, P256KeyPair? pairing}) async {
    await disconnect();
    _state = DeviceLinkState.connecting;
    _error = null;
    notifyListeners();
    try {
      final t = await open();
      _transport = t;
      _client = CkClient(t);
      t.done.then((_) {
        if (identical(_transport, t)) {
          _state = DeviceLinkState.disconnected;
          _client = null;
          notifyListeners();
        }
      });
      _state = DeviceLinkState.connected;
      _hello = await _client!.hello(expectIdentity: pin, pairingKey: pairing);
      _info = await _client!.info();
      notifyListeners();
      return _info!;
    } catch (e) {
      _error = e.toString();
      await disconnect(notify: false);
      _state = DeviceLinkState.disconnected;
      notifyListeners();
      rethrow;
    }
  }

  Future<DeviceInfo> refreshInfo() async {
    _info = await client.info();
    notifyListeners();
    return _info!;
  }

  /// Re-runs the handshake on the current link (e.g. after a factory reset
  /// rotated the device identity during setup).
  Future<DeviceInfo> rehandshake() async {
    _hello = await client.hello();
    return refreshInfo();
  }

  Future<void> disconnect({bool notify = true}) async {
    final t = _transport;
    final c = _client;
    _transport = null;
    _client = null;
    _info = null;
    _hello = null;
    _state = DeviceLinkState.disconnected;
    await c?.dispose();
    await t?.close();
    if (notify) notifyListeners();
  }

  @override
  void dispose() {
    disconnect(notify: false);
    super.dispose();
  }
}
