import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/device/serial_transport.dart';
import '../../core/device/simulated_device.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/fun.dart';
import '../../widgets/keeper.dart';

/// Unlocking needs the paired CheeseKeeper nearby: the device checks the
/// password (challenge/response inside the encrypted session), so a stolen
/// phone cannot even open the wallet.
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _password = TextEditingController();
  final _focus = FocusNode();
  String? _error;
  String? _status;
  bool _busy = false;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    // The Keeper shuts its eyes while you type.
    _password.addListener(_refresh);
    _focus.addListener(_refresh);
  }

  void _refresh() => setState(() {});

  @override
  void dispose() {
    _password.dispose();
    _focus.dispose();
    super.dispose();
  }

  KeeperMood get _mood {
    if (_busy) return KeeperMood.thinking;
    if (_password.text.isNotEmpty && (_focus.hasFocus || !_obscure)) return KeeperMood.shy;
    if (_error != null) return KeeperMood.alarmed;
    return KeeperMood.watching;
  }

  String get _bubble => switch (_mood) {
        KeeperMood.thinking => 'Waking up your CheeseKeeper…',
        KeeperMood.shy => "I'm not looking!",
        KeeperMood.alarmed => "Hmm, that didn't work. More below.",
        _ => '${greeting()} Your password, please.',
      };

  Future<void> _login() async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final record = session.record;
    if (record == null) return;
    if (_password.text.isEmpty) {
      setState(() => _error = 'Enter your password.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Connecting to ${record.deviceName ?? 'your CheeseKeeper'}…';
    });
    try {
      final info = await dm.connectSaved(record.deviceId, record.deviceIdentity, record.pairingKey);
      if (!info.provisioned) throw CkDeviceException('not_provisioned');
      if (info.lockedMs > 0) throw CkDeviceException('locked', retryMs: info.lockedMs);
      setState(() => _status = 'Checking your password on the device…');
      await WalletService.login(client: dm.client, record: record, password: _password.text);
      _password.clear();
      session.markLoggedIn();
      if (!mounted) return;
      Navigator.of(context).pushNamedAndRemoveUntil('/main', (_) => false);
    } on CkDeviceException catch (e) {
      setState(() => _error = e.code == 'simulator_disabled'
          ? 'This wallet was paired with the simulator, which release builds do not include.'
          : e.message);
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  /// Connects over the cable first; the password step then uses it.
  Future<void> _useUsb() async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final record = session.record;
    if (record == null) return;
    try {
      final port = await SerialTransport.choose(); // first: the port list needs this click
      if (port == null || !mounted) return;
      setState(() {
        _busy = true;
        _error = null;
        _status = 'Saying hi over the cable…';
      });
      await dm.connectUsb(port, pin: record.deviceIdentity, pairing: record.pairingKey);
      if (mounted) setState(() => _status = 'Connected over USB. Now your password.');
    } on CkDeviceException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startOver() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set up again?'),
        content: const Text(
            'This removes the wallet from this phone. To use it again you need your recovery '
            'phrase, and your CheeseKeeper must be factory-reset (hold BOOT for 10 s) before '
            'it can be paired again. Your funds stay on the blockchain.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Remove wallet')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await context.read<DeviceManager>().disconnect();
    if (!mounted) return;
    await context.read<WalletSession>().forgetWallet();
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<WalletSession>();
    final record = session.record;
    final theme = Theme.of(context);
    final addr = record?.address ?? '';
    return Scaffold(
      appBar: AppBar(title: const Wordmark(), actions: const [
        Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip()),
      ]),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Center(child: Keeper(size: 150, mood: _mood, playful: true)),
                const SizedBox(height: 8),
                Center(child: SpeechBubble(_bubble, tailSide: AxisDirection.up)),
                const SizedBox(height: 18),
                Text('Welcome back', textAlign: TextAlign.center, style: theme.textTheme.displayMedium),
                const SizedBox(height: 10),
                Center(child: AddressPill(addr)),
                const SizedBox(height: 10),
                Text('Keep ${record?.deviceName ?? 'your CheeseKeeper'} switched on and nearby, and '
                    'press its BOOT button: it shows itself for a minute after a press. It checks '
                    'your password, not this phone.',
                    textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
                const SizedBox(height: 24),
                TextField(
                  controller: _password,
                  focusNode: _focus,
                  obscureText: _obscure,
                  enabled: !_busy,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: 'Password',
                    suffixIcon: IconButton(
                      icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
                      onPressed: () => setState(() => _obscure = !_obscure),
                    ),
                  ),
                  onSubmitted: (_) => _login(),
                ),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: _busy ? null : _login,
                  child: _busy
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Unlock'),
                ),
                if (_status != null) ...[
                  const SizedBox(height: 12),
                  Text(_status!, textAlign: TextAlign.center),
                ],
                if (_error != null) ...[const SizedBox(height: 16), MessageBanner(_error!)],
                if (SerialTransport.supported &&
                    record?.deviceId != SimulatedDevice.simulatorId &&
                    !context.watch<DeviceManager>().isUsb) ...[
                  const SizedBox(height: 8),
                  TextButton.icon(
                    onPressed: _busy ? null : _useUsb,
                    icon: const Icon(Icons.usb),
                    label: const Text('Use a USB cable'),
                  ),
                ],
                const SizedBox(height: 24),
                TextButton(
                  onPressed: _busy ? null : _startOver,
                  child: const Text('Lost your device or password? Set up again'),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
