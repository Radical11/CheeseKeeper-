// Owns the connection to the CheeseKeeper (real over BLE, or the debug-only
// simulator) and exposes it to the UI.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ble_transport.dart';
import 'ck_protocol.dart';
import 'simulated_device.dart';

enum DeviceLinkState { disconnected, connecting, connected }

class DeviceManager extends ChangeNotifier {
  static const _simStateKey = 'ck_sim_device_state';

  /// The simulator gives no hardware protection, so it is offered only in
  /// debug builds (or when explicitly enabled for tests/demos).
  static bool simulatorAllowed = kDebugMode;

  CkTransport? _transport;
  CkClient? _client;
  DeviceInfo? _info;
  DeviceLinkState _state = DeviceLinkState.disconnected;
  String? _error;

  DeviceLinkState get state => _state;
  bool get isConnected => _state == DeviceLinkState.connected && (_transport?.isConnected ?? false);
  DeviceInfo? get info => _info;
  String? get error => _error;
  String? get deviceId => _transport?.id;
  String? get deviceName => _transport?.name;
  bool get isSimulator => _transport is SimulatedDevice;
  SimulatedDevice? get simulator => _transport is SimulatedDevice ? _transport as SimulatedDevice : null;

  CkClient get client {
    final c = _client;
    if (c == null || !isConnected) throw CkDeviceException('disconnected');
    return c;
  }

  Future<DeviceInfo> connectBle(BluetoothDevice device) =>
      _connect(() => BleTransport.connect(device));

  Future<DeviceInfo> connectSimulator() => _connect(() async {
        final prefs = await SharedPreferences.getInstance();
        final sim = SimulatedDevice(
          load: () async => prefs.getString(_simStateKey),
          save: (s) => prefs.setString(_simStateKey, s),
        );
        await sim.connect();
        return sim;
      });

  /// Reconnects to the device a wallet was paired with.
  Future<DeviceInfo> connectSaved(String deviceId) async {
    if (isConnected && _transport!.id == deviceId) return refreshInfo();
    if (deviceId == SimulatedDevice.simulatorId) {
      if (!simulatorAllowed) {
        throw CkDeviceException('simulator_disabled');
      }
      return connectSimulator();
    }
    return _connect(() async {
      final device = await BleTransport.find(deviceId);
      if (device == null) {
        throw BleUnavailableException(
            'Your CheeseKeeper was not found. Make sure it is powered and nearby.');
      }
      return BleTransport.connect(device);
    });
  }

  Future<DeviceInfo> _connect(Future<CkTransport> Function() open) async {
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

  Future<void> disconnect({bool notify = true}) async {
    final t = _transport;
    final c = _client;
    _transport = null;
    _client = null;
    _info = null;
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
