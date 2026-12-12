import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../core/chain/networks.dart';
import '../core/device/ble_transport.dart';
import '../core/device/ck_protocol.dart';
import '../core/device/device_manager.dart';
import '../core/device/serial_transport.dart';
import '../theme.dart';
import 'keeper.dart';

/// An address the way the CheeseKeeper screen prints it: groups of four
/// characters ("0x5a Aeb6 053F ..."), easy to compare group by group.
String screenAddress(String address) {
  final b = StringBuffer();
  for (var i = 0; i < address.length; i += 4) {
    if (i > 0) b.write(' ');
    b.write(address.substring(i, i + 4 > address.length ? address.length : i + 4));
  }
  return b.toString();
}

/// Shows "press the button on your CheeseKeeper" while the device waits for
/// physical confirmation. Pass [show] as the `onButton` callback and call
/// [close] when the request finishes.
class ButtonPrompt {
  ButtonPrompt(this.context, {this.onCancel, this.action = 'approve this request', this.check});

  final BuildContext context;
  final Future<void> Function()? onCancel;
  final String action;

  /// What the device should be showing (its screen or serial console), for
  /// the user to compare before pressing the button.
  final String? check;
  bool _open = false;
  NavigatorState? _nav;

  void show(int timeoutMs) {
    if (_open || !context.mounted) return;
    _open = true;
    _nav = Navigator.of(context, rootNavigator: true);
    final dm = context.read<DeviceManager>();
    final sim = dm.simulator;
    final screen = dm.hello?.display ?? dm.info?.display ?? false;
    final touch = dm.hello?.touch ?? dm.info?.touch ?? false;
    ButtonRequest? request;
    try {
      request = dm.client.lastButtonRequest;
    } on CkDeviceException {
      request = null;
    }
    final hold = (request?.holdMs ?? 0) > 0;
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (_) => _ButtonPromptDialog(
        timeoutMs: timeoutMs,
        action: action,
        check: check,
        screen: screen,
        payee: request?.payee,
        like: request?.like,
        feeHigh: request?.feeHigh ?? false,
        holdMs: request?.holdMs ?? 0,
        isSimulator: sim != null,
        touch: touch,
        onSimPress: sim == null ? null : (hold ? sim.holdButton : sim.pressButton),
        onSimRefuse: sim?.refuse,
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
    this.check,
    this.screen = false,
    this.payee,
    this.like,
    this.feeHigh = false,
    this.holdMs = 0,
    this.onCancel,
    this.onSimPress,
    this.onSimRefuse,
    this.touch = false,
  });

  final int timeoutMs;
  final String action;
  final String? check;
  final bool screen;

  /// For a payment: 'known', 'new' or 'lookalike' (the device's payee list).
  final String? payee;

  /// For a lookalike: the address paid before that it imitates.
  final String? like;

  /// The network fee is above 0.01 ETH: the device asks for a hold.
  final bool feeHigh;

  /// How long BOOT must be held (lookalike or high fee); 0 for a press.
  final int holdMs;
  final bool isSimulator;
  final VoidCallback? onCancel;
  final VoidCallback? onSimPress;
  final VoidCallback? onSimRefuse;

  /// The device has touch buttons (NO / OK) as well as BOOT.
  final bool touch;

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

  Widget _payeeBanner(BuildContext context) {
    final theme = Theme.of(context);
    final (IconData icon, Color color, String title, String body) = switch (widget.payee) {
      'known' => (
          Icons.verified_outlined,
          CkColors.chive,
          'Known payee',
          'This device has paid this address before.'
        ),
      'lookalike' => (
          Icons.gpp_bad_outlined,
          theme.colorScheme.error,
          'LOOKALIKE ADDRESS',
          'It starts and ends like ${widget.like == null ? 'an address' : screenAddress(EthereumAddress.fromHex(widget.like!).hexEip55)}, '
              'which you paid before, but it is a DIFFERENT address. This is how address-poisoning '
              'scams work: check where you copied it from. To sign anyway, ${_holdText()}.'
        ),
      _ => (
          Icons.new_releases_outlined,
          CkColors.cheddar,
          'New payee',
          'This device has never paid this address. Check every group of characters.'
        ),
    };
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: color, size: 22),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: TextStyle(color: color, fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(body, style: theme.textTheme.bodySmall),
          ]),
        ),
      ]),
    );
  }

  String _holdText() {
    final secs = (widget.holdMs / 1000).ceil();
    return widget.touch
        ? 'keep a finger on HOLD on its screen (or hold BOOT) for $secs seconds'
        : 'HOLD the BOOT button for $secs seconds';
  }

  Widget _feeBanner(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.error;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.local_gas_station_outlined, color: color, size: 22),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('HIGH NETWORK FEE', style: TextStyle(color: color, fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(
                'The fee can reach more than 0.01 ETH, far above a normal payment. The device '
                'shows the exact amount first. If you did not choose a fast fee on a busy '
                'network, refuse. To sign anyway, ${_holdText()}.',
                style: theme.textTheme.bodySmall),
          ]),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final gold = Theme.of(context).colorScheme.primary;
    final hold = widget.holdMs > 0;
    final secs = (widget.holdMs / 1000).ceil();
    final press = switch ((hold, widget.touch)) {
      (true, true) => 'keep a finger on HOLD on its screen (or hold BOOT) for $secs s',
      (true, false) => 'hold its BOOT button for $secs s',
      (false, true) => 'tap OK on its screen (or press BOOT)',
      (false, false) => 'press its BOOT button',
    };
    return PopScope(
      canPop: false,
      child: AlertDialog(
        icon: Keeper(
          size: 104,
          mood: switch (widget.payee) {
            _ when widget.feeHigh => KeeperMood.alarmed,
            'lookalike' => KeeperMood.alarmed,
            'known' => KeeperMood.idle,
            _ => KeeperMood.watching,
          },
        ),
        title: const Text('Confirm on your CheeseKeeper'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.feeHigh) _feeBanner(context),
            if (widget.payee != null) _payeeBanner(context),
            Text(
              widget.isSimulator
                  ? (hold
                      ? 'The simulated device needs a hold for this one: use "Hold (simulator)".'
                      : 'The simulated device will "press" its button automatically.')
                  : widget.screen
                      ? 'Check the CheeseKeeper\'s own screen, then $press to '
                          '${widget.action}. ${widget.touch ? 'If anything looks different, tap NO there.' : 'Do not confirm if the screen shows anything else.'}'
                      : 'On the device, $press to ${widget.action}.\n'
                          'Its LED blinks fast while it waits. Do not confirm if you '
                          'did not start this.',
              textAlign: TextAlign.center,
            ),
            if (widget.check != null && !widget.isSimulator) ...[
              const SizedBox(height: 12),
              Text(widget.screen ? 'The screen must show:' : 'Its serial console shows:',
                  style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: CkColors.cellar,
                  border: Border.all(color: CkColors.rindEdge),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SelectableText(widget.check!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13, height: 1.4)),
              ),
            ],
            const SizedBox(height: 16),
            Text('$_left s',
                style: TextStyle(
                    color: gold,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()])),
          ],
        ),
        actions: [
          if (widget.onSimRefuse != null)
            TextButton(onPressed: widget.onSimRefuse, child: const Text('NO (simulator)')),
          if (widget.onSimPress != null)
            TextButton(
                onPressed: widget.onSimPress,
                child: Text(hold ? 'Hold (simulator)' : 'Press now (simulator)')),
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
    final color = switch (dm.state) {
      DeviceLinkState.connected => CkColors.chive,
      DeviceLinkState.connecting => CkColors.cheddar,
      DeviceLinkState.disconnected => CkColors.wax,
    };
    final label = switch (dm.state) {
      DeviceLinkState.connected => dm.isSimulator ? 'Simulator' : (dm.isUsb ? 'USB' : 'Connected'),
      DeviceLinkState.connecting => 'Connecting…',
      DeviceLinkState.disconnected => 'Not connected',
    };
    return Tooltip(
      message: dm.deviceName ?? 'CheeseKeeper',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          KeeperEyes(open: connected, color: color, size: 18),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }
}

/// The device has a touch screen with NO / OK buttons (firmware 4.3+).
bool deviceHasTouch(DeviceManager dm) => dm.hello?.touch ?? dm.info?.touch ?? false;

/// "press its BOOT button", or the touch version: what confirms on the device.
String confirmOnDevice(DeviceManager dm) =>
    deviceHasTouch(dm) ? 'tap OK on its screen (or press BOOT)' : 'press its BOOT button';

/// Result of [showDevicePicker].
sealed class PickedDevice {}

class PickedBle extends PickedDevice {
  PickedBle(this.device);
  final BluetoothDevice device;
}

class PickedSimulator extends PickedDevice {}

class PickedUsb extends PickedDevice {
  PickedUsb(this.port);
  final UsbPort port;
}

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

  /// In a browser with Web Serial the user chooses Bluetooth or the cable
  /// first: each opens the browser's own window, which needs a click.
  final bool _offerUsb = SerialTransport.supported;

  @override
  void initState() {
    super.initState();
    if (BleTransport.isPlatformSupported && !_offerUsb) _scan();
  }

  Future<void> _pickUsb() async {
    try {
      final port = await SerialTransport.choose();
      if (port != null && mounted) Navigator.pop(context, PickedUsb(port));
    } on UsbLinkException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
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
            if (_offerUsb) ...[
              Card(
                child: ListTile(
                  leading: const Icon(Icons.bluetooth),
                  title: const Text('Bluetooth'),
                  subtitle: const Text('Press BOOT on the board, then pick CheeseKeeper-XXXX in the '
                      'window your browser opens.'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _scanning ? null : _scan,
                ),
              ),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.usb),
                  title: const Text('USB cable'),
                  subtitle: const Text('Plug the board into this computer, then pick its port '
                      '(CP210x or CH340). No Bluetooth needed.'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _pickUsb,
                ),
              ),
            ],
            if (BleTransport.isPlatformSupported && !_scanning && _results.isEmpty && _error == null && !_offerUsb)
              _Note(kIsWeb
                  ? 'No CheeseKeeper chosen. Press BOOT on the board first (a set-up board shows itself '
                      'for a minute after a press). Your browser should then open its own Bluetooth window listing '
                      'CheeseKeeper-XXXX: pick it and click Pair. If no window appeared, open this page in '
                      'Chrome or Edge (embedded browsers cannot do Bluetooth), check Bluetooth is on, and '
                      'tap the refresh button.'
                  : 'No CheeseKeeper found. Check that it is powered and press its BOOT button: a '
                      'set-up device shows itself for a minute after a press. It must not be connected '
                      'to another phone.'),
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
                  subtitle: const Text('Demo and debug builds only. Runs inside the app: no '
                      'hardware protection - never use with real funds.'),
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

/// The wallet address, shortened, in a pill; tap to copy.
class AddressPill extends StatelessWidget {
  const AddressPill(this.address, {super.key});
  final String address;

  @override
  Widget build(BuildContext context) => Material(
        color: CkColors.rindHigh,
        shape: const StadiumBorder(side: BorderSide(color: CkColors.rindEdge)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: address.isEmpty ? null : () => copyText(context, address),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(shortAddress(address, head: 8, tail: 6),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13, color: CkColors.brie)),
              const SizedBox(width: 8),
              const Icon(Icons.copy_rounded, size: 15, color: CkColors.parchment),
            ]),
          ),
        ),
      );
}

/// 0x1234…abcd
String shortAddress(String a, {int head = 6, int tail = 4}) =>
    a.length > head + tail + 1 ? '${a.substring(0, head)}…${a.substring(a.length - tail)}' : a;

/// Opens a web page (block explorer, faucet) outside the app.
Future<void> openExternal(BuildContext context, String url) async {
  final messenger = ScaffoldMessenger.of(context);
  final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  if (!ok) messenger.showSnackBar(SnackBar(content: Text('Could not open $url')));
}

/// Copies [text] and confirms with a snack bar.
void copyText(BuildContext context, String text, {String what = 'Address'}) {
  Clipboard.setData(ClipboardData(text: text));
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$what copied')));
}

/// Shows which network the wallet is on; red for real funds.
class NetworkChip extends StatelessWidget {
  const NetworkChip(this.network, {super.key});
  final EvmNetwork network;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = network.realFunds
        ? theme.colorScheme.error
        : (network.isLocal ? theme.colorScheme.secondary : theme.colorScheme.primary);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Text(network.name, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

/// Card with a small coloured heading, used for grouped settings.
class SectionCard extends StatelessWidget {
  const SectionCard({super.key, required this.title, required this.children, this.icon});
  final String title;
  final IconData? icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            if (icon != null) ...[Icon(icon, size: 18, color: theme.colorScheme.primary), const SizedBox(width: 8)],
            Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 12),
          ...children,
        ]),
      ),
    );
  }
}

/// A label/value row for review sheets and detail dialogs.
class DetailRow extends StatelessWidget {
  const DetailRow(this.label, this.value, {super.key, this.mono = false, this.emphasis = false, this.sub});
  final String label;
  final String value;
  final String? sub;
  final bool mono;
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 96, child: Text(label, style: theme.textTheme.bodyMedium)),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            SelectableText(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontFamily: mono ? 'monospace' : null,
                fontSize: emphasis ? 17 : 14,
                fontWeight: emphasis ? FontWeight.w700 : FontWeight.w500,
                color: theme.colorScheme.onSurface,
              ),
            ),
            if (sub != null)
              Text(sub!, textAlign: TextAlign.right, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ]),
        ),
      ]),
    );
  }
}

/// Asks for the wallet password. Returns null when cancelled.
Future<String?> askPassword(BuildContext context, {required String title, required String action, String? message}) {
  final ctrl = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (message != null) ...[Text(message), const SizedBox(height: 12)],
        TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Password'),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: Text(action)),
      ],
    ),
  ).whenComplete(ctrl.dispose);
}
