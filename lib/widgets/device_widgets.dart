import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:provider/provider.dart';

import '../core/device/ble_transport.dart';
import '../core/device/device_manager.dart';

/// Shows "press the button on your CheeseKeeper" while the device waits for
/// physical confirmation. Pass [show] as the `onButton` callback and call
/// [close] when the request finishes.
class ButtonPrompt {
  ButtonPrompt(this.context, {this.onCancel, this.action = 'approve this request'});

  final BuildContext context;
  final Future<void> Function()? onCancel;
  final String action;
  bool _open = false;
  NavigatorState? _nav;

  void show(int timeoutMs) {
    if (_open || !context.mounted) return;
    _open = true;
    _nav = Navigator.of(context, rootNavigator: true);
    final sim = context.read<DeviceManager>().simulator;
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (_) => _ButtonPromptDialog(
        timeoutMs: timeoutMs,
        action: action,
        isSimulator: sim != null,
        onSimPress: sim?.pressButton,
        onCancel: onCancel == null
            ? null
            : () async {
                close();
                await onCancel!();
              },
      ),
    ).then((_) => _open = false);
  }

  void close() {
    if (_open) {
      _open = false;
      _nav?.pop();
    }
  }
}

class _ButtonPromptDialog extends StatefulWidget {
  const _ButtonPromptDialog({
    required this.timeoutMs,
    required this.action,
    required this.isSimulator,
    this.onCancel,
    this.onSimPress,
  });

  final int timeoutMs;
  final String action;
  final bool isSimulator;
  final VoidCallback? onCancel;
  final VoidCallback? onSimPress;

  @override
  State<_ButtonPromptDialog> createState() => _ButtonPromptDialogState();
}

class _ButtonPromptDialogState extends State<_ButtonPromptDialog> {
  late int _left = (widget.timeoutMs / 1000).ceil();
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_left > 0) setState(() => _left--);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gold = Theme.of(context).colorScheme.primary;
    return PopScope(
      canPop: false,
      child: AlertDialog(
        icon: Icon(Icons.touch_app, size: 48, color: gold),
        title: const Text('Confirm on your CheeseKeeper'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.isSimulator
                  ? 'The simulated device will "press" its button automatically.'
                  : 'Press the BOOT button on the device to ${widget.action}.\n'
                      'Its LED is blinking fast while it waits.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Text('$_left s', style: TextStyle(color: gold, fontSize: 20, fontWeight: FontWeight.w600)),
          ],
        ),
        actions: [
          if (widget.onSimPress != null)
            TextButton(onPressed: widget.onSimPress, child: const Text('Press now (simulator)')),
          if (widget.onCancel != null)
            TextButton(onPressed: widget.onCancel, child: const Text('Cancel')),
        ],
      ),
    );
  }
}

/// Small indicator for the app bar.
class DeviceStatusChip extends StatelessWidget {
  const DeviceStatusChip({super.key});

  @override
  Widget build(BuildContext context) {
    final dm = context.watch<DeviceManager>();
    final connected = dm.isConnected;
    final color = connected ? Colors.greenAccent : Colors.redAccent;
    final label = switch (dm.state) {
      DeviceLinkState.connected => dm.isSimulator ? 'Simulator' : 'Connected',
      DeviceLinkState.connecting => 'Connecting…',
      DeviceLinkState.disconnected => 'Not connected',
    };
    return Tooltip(
      message: dm.deviceName ?? 'CheeseKeeper',
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(connected ? Icons.bluetooth_connected : Icons.bluetooth_disabled, color: color, size: 18),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

/// Result of [showDevicePicker].
sealed class PickedDevice {}

class PickedBle extends PickedDevice {
  PickedBle(this.device);
  final BluetoothDevice device;
}

class PickedSimulator extends PickedDevice {}

/// Bottom sheet that scans for CheeseKeepers and lets the user pick one.
Future<PickedDevice?> showDevicePicker(BuildContext context) => showModalBottomSheet<PickedDevice>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const _DevicePicker(),
    );

class _DevicePicker extends StatefulWidget {
  const _DevicePicker();

  @override
  State<_DevicePicker> createState() => _DevicePickerState();
}

class _DevicePickerState extends State<_DevicePicker> {
  List<ScanResult> _results = [];
  bool _scanning = false;
  String? _error;
  StreamSubscription<List<ScanResult>>? _sub;

  @override
  void initState() {
    super.initState();
    if (BleTransport.isPlatformSupported) _scan();
  }

  void _scan() {
    _sub?.cancel();
    setState(() {
      _scanning = true;
      _error = null;
      _results = [];
    });
    _sub = BleTransport.scan().listen(
      (r) {
        if (mounted) setState(() => _results = r);
      },
      onError: (Object e) {
        if (mounted) {
          setState(() {
            _error = e.toString();
            _scanning = false;
          });
        }
      },
      onDone: () {
        if (mounted) setState(() => _scanning = false);
      },
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    if (_scanning) BleTransport.stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Text('Choose your CheeseKeeper', style: theme.textTheme.titleLarge),
              const Spacer(),
              if (_scanning)
                const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              else if (BleTransport.isPlatformSupported)
                IconButton(onPressed: _scan, icon: const Icon(Icons.refresh), tooltip: 'Scan again'),
            ]),
            const SizedBox(height: 8),
            if (!BleTransport.isPlatformSupported)
              const _Note('Bluetooth is not available in this build. Run the app on Android to use a real device.'),
            if (_error != null) _Note(_error!, error: true),
            if (BleTransport.isPlatformSupported && !_scanning && _results.isEmpty && _error == null)
              const _Note('No CheeseKeeper found. Check that it is powered (LED blinks every 2 s) '
                  'and not connected to another phone.'),
            for (final r in _results)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.memory),
                  title: Text(r.device.platformName.isNotEmpty
                      ? r.device.platformName
                      : (r.advertisementData.advName.isNotEmpty ? r.advertisementData.advName : 'CheeseKeeper')),
                  subtitle: Text('${r.device.remoteId.str}   signal ${r.rssi} dBm'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(context, PickedBle(r.device)),
                ),
              ),
            if (DeviceManager.simulatorAllowed) ...[
              const SizedBox(height: 8),
              Card(
                color: theme.colorScheme.surfaceContainerHighest,
                child: ListTile(
                  leading: const Icon(Icons.science_outlined),
                  title: const Text('Simulated CheeseKeeper'),
                  subtitle: const Text('Debug builds only. Runs inside the app: no hardware '
                      'protection - never use with real funds.'),
                  onTap: () => Navigator.pop(context, PickedSimulator()),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {this.error = false});
  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(text,
            style: TextStyle(color: error ? Theme.of(context).colorScheme.error : null)),
      );
}

/// Error/info banner used across screens.
class MessageBanner extends StatelessWidget {
  const MessageBanner(this.text, {super.key, this.isError = true});
  final String text;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final c = isError ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.1),
        border: Border.all(color: c.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(isError ? Icons.error_outline : Icons.info_outline, color: c, size: 20),
        const SizedBox(width: 8),
        Expanded(child: Text(text)),
      ]),
    );
  }
}
