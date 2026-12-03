import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../widgets/device_widgets.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _rpc = TextEditingController(text: ChainService.rpcUrl);
  String? _rpcResult;
  bool _rpcError = false;
  bool _busy = false;

  @override
  void dispose() {
    _rpc.dispose();
    super.dispose();
  }

  Future<void> _saveRpc() async {
    setState(() {
      _busy = true;
      _rpcResult = null;
    });
    try {
      await ChainService.saveRpcUrl(_rpc.text);
      final s = await ChainService.status();
      _rpcResult = 'Connected: ${s.networkName}, block ${s.blockNumber}';
      _rpcError = false;
    } catch (e) {
      _rpcResult = e.toString();
      _rpcError = true;
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<String?> _askPassword(String title, String action) {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Password'),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: Text(action)),
        ],
      ),
    ).whenComplete(ctrl.dispose);
  }

  Future<CkClient> _client() async {
    final dm = context.read<DeviceManager>();
    final vault = context.read<WalletSession>().vault!;
    if (!dm.isConnected) await dm.connectSaved(vault.deviceId!);
    return dm.client;
  }

  Future<void> _showPhrase() async {
    final password = await _askPassword('Show recovery phrase', 'Unlock');
    if (password == null || password.isEmpty || !mounted) return;
    final vault = context.read<WalletSession>().vault!;
    setState(() => _busy = true);
    try {
      final client = await _client();
      if (!mounted) return;
      final prompt = ButtonPrompt(context, action: 'show your recovery phrase', onCancel: client.cancel);
      final secrets = await WalletService.unlock(
        client: client,
        vault: vault,
        password: password,
        onButton: prompt.show,
      ).whenComplete(prompt.close);
      final phrase = secrets.mnemonic;
      secrets.dispose();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Recovery phrase'),
          content: SelectableText(
            phrase ?? 'This wallet was imported from a private key and has no recovery phrase. '
                'Keep a backup of that key instead.',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 16),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done'))],
        ),
      );
    } catch (e) {
      _snack(e is CkDeviceException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _eraseAll() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Erase CheeseKeeper and remove wallet?'),
        content: const Text('The device secret is destroyed and the wallet is removed from this '
            'phone. Only your recovery phrase can restore the funds afterwards.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Erase')),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    final password = await _askPassword('Confirm with password', 'Erase');
    if (password == null || password.isEmpty || !mounted) return;
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    setState(() => _busy = true);
    try {
      final client = await _client();
      if (!mounted) return;
      final prompt = ButtonPrompt(context, action: 'erase it', onCancel: client.cancel);
      await WalletService.wipeEverything(
        client: client,
        vault: session.vault!,
        password: password,
        onButton: prompt.show,
      ).whenComplete(prompt.close);
      await dm.disconnect();
      await session.forgetWallet();
      if (mounted) Navigator.of(context).pushNamedAndRemoveUntil('/', (_) => false);
    } catch (e) {
      _snack(e is CkDeviceException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _snack(String msg) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final dm = context.watch<DeviceManager>();
    final vault = context.watch<WalletSession>().vault;
    final info = dm.info;
    final theme = Theme.of(context);

    Widget section(String title, List<Widget> children) => Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(title, style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.primary)),
              const SizedBox(height: 12),
              ...children,
            ]),
          ),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: AbsorbPointer(
        absorbing: _busy,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (_busy) const LinearProgressIndicator(),
          section('Blockchain node', [
            TextField(
              controller: _rpc,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'JSON-RPC URL',
                helperText: 'Local Ganache: http://<your PC IP>:8545 (emulator: http://10.0.2.2:8545)',
                helperMaxLines: 3,
              ),
            ),
            const SizedBox(height: 12),
            ElevatedButton(onPressed: _saveRpc, child: const Text('Save & test')),
            if (_rpcResult != null) ...[const SizedBox(height: 12), MessageBanner(_rpcResult!, isError: _rpcError)],
          ]),
          section('CheeseKeeper device', [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(dm.isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled),
              title: Text(vault?.deviceName ?? dm.deviceName ?? 'CheeseKeeper'),
              subtitle: Text([
                if (vault?.deviceId != null) vault!.deviceId!,
                if (info != null) 'Firmware ${info.firmware}',
                if (info != null) 'Wrong-password counter ${info.failures}/${info.maxFailures}',
              ].join('\n')),
            ),
            if (dm.isConnected)
              OutlinedButton(onPressed: () => dm.disconnect(), child: const Text('Disconnect'))
            else
              OutlinedButton(
                onPressed: () async {
                  try {
                    await dm.connectSaved(vault!.deviceId!);
                  } catch (e) {
                    _snack(e.toString());
                  }
                },
                child: const Text('Connect'),
              ),
          ]),
          section('Security', [
            OutlinedButton.icon(
              onPressed: _showPhrase,
              icon: const Icon(Icons.visibility_outlined),
              label: const Text('Show recovery phrase'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () {
                context.read<WalletSession>().lock();
                Navigator.of(context).pushNamedAndRemoveUntil('/', (_) => false);
              },
              icon: const Icon(Icons.lock_outline),
              label: const Text('Lock wallet'),
            ),
          ]),
          section('Danger zone', [
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: theme.colorScheme.error),
              onPressed: _eraseAll,
              icon: const Icon(Icons.delete_forever_outlined),
              label: const Text('Erase device & remove wallet'),
            ),
          ]),
          const SizedBox(height: 8),
          Text(
            'CheeseKeeper splits your wallet key between this phone and the ESP32 device. '
            'Your password is verified by the device, which erases itself after '
            '${info?.maxFailures ?? 10} wrong attempts.',
            style: theme.textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ]),
      ),
    );
  }
}
