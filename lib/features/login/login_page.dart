import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../widgets/device_widgets.dart';

/// Login needs the paired CheeseKeeper nearby: the device itself checks the
/// password (challenge/response), so a stolen phone cannot even log in.
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _password = TextEditingController();
  String? _error;
  String? _status;
  bool _busy = false;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final vault = session.vault;
    if (vault == null) return;
    if (_password.text.isEmpty) {
      setState(() => _error = 'Enter your password.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Connecting to ${vault.deviceName ?? 'your CheeseKeeper'}…';
    });
    try {
      if (!dm.isConnected || dm.deviceId != vault.deviceId) {
        await dm.connectSaved(vault.deviceId!);
      }
      final info = await dm.refreshInfo();
      if (!info.provisioned) {
        throw CkDeviceException('not_provisioned');
      }
      setState(() => _status = 'Checking password on the device…');
      await WalletService.login(client: dm.client, vault: vault, password: _password.text);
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

  Future<void> _startOver() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set up again?'),
        content: const Text(
            'This removes the wallet from this phone. You will need your recovery phrase '
            'to restore it, and your CheeseKeeper must be factory-reset (hold BOOT for 10 s) '
            'before pairing again.'),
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
    final vault = session.vault;
    final theme = Theme.of(context);
    final addr = vault?.address ?? '';
    return Scaffold(
      appBar: AppBar(title: const Text('CheeseKeeper'), actions: const [
        Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip()),
      ]),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Icon(Icons.lock_outline, size: 64, color: theme.colorScheme.primary),
                const SizedBox(height: 16),
                Text('Welcome back', textAlign: TextAlign.center, style: theme.textTheme.displayMedium),
                const SizedBox(height: 8),
                Text(
                  addr.length > 12 ? '${addr.substring(0, 8)}…${addr.substring(addr.length - 6)}' : addr,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                const SizedBox(height: 8),
                Text('Keep ${vault?.deviceName ?? 'your CheeseKeeper'} powered and nearby.',
                    textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
                const SizedBox(height: 24),
                TextField(
                  controller: _password,
                  obscureText: true,
                  enabled: !_busy,
                  decoration: const InputDecoration(labelText: 'Password'),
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
                const SizedBox(height: 24),
                TextButton(
                  onPressed: _busy ? null : _startOver,
                  child: const Text('Lost your device or password? Restore with recovery phrase'),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
