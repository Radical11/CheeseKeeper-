import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/chain/networks.dart';
import '../../core/crypto/ck_crypto.dart' show defaultKdfIterations;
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
  late String _netKey = ChainService.network.key;
  late final TextEditingController _rpc = TextEditingController(text: ChainService.rpcUrl);
  String? _netResult;
  bool _netError = false;
  bool _busy = false;

  @override
  void dispose() {
    _rpc.dispose();
    super.dispose();
  }

  Future<void> _pickNetwork(String key) async {
    setState(() {
      _netKey = key;
      _netResult = null;
    });
    if (key == ChainService.network.key) {
      _rpc.text = ChainService.rpcUrl;
    } else {
      _rpc.text = switch (key) {
        'sepolia' => Networks.sepolia.rpcUrl,
        'mainnet' => Networks.mainnet.rpcUrl,
        'local' => await ChainService.defaultLocalRpcUrl(),
        _ => '',
      };
    }
  }

  Future<void> _applyNetwork() async {
    final url = _rpc.text.trim();
    final candidate = switch (_netKey) {
      'sepolia' => Networks.sepolia.withRpc(url),
      'mainnet' => Networks.mainnet.withRpc(url),
      'local' => Networks.local(url),
      _ => Networks.custom(url, 0),
    };
    if (candidate.realFunds && ChainService.network.key != 'mainnet') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Switch to Ethereum mainnet?'),
          content: const Text('On mainnet you send real money and pay real fees. Transactions cannot be '
              'undone. CheeseKeeper is a DIY device: start with small amounts.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Use mainnet')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() {
      _busy = true;
      _netResult = null;
    });
    try {
      final s = await ChainService.selectNetwork(candidate);
      _netResult = 'Connected to ${s.networkName} (chain ${s.chainId}), block ${s.blockNumber}.';
      _netError = false;
      _netKey = s.network.key;
    } catch (e) {
      _netResult = e.toString();
      _netError = true;
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<CkClient> _client() async {
    final dm = context.read<DeviceManager>();
    final record = context.read<WalletSession>().record!;
    await dm.connectSaved(record.deviceId, record.deviceIdentity, record.pairingKey);
    return dm.client;
  }

  Future<void> _checkPhrase() async {
    final record = context.read<WalletSession>().record!;
    if (!record.hasMnemonic) {
      _snack('This wallet was imported from a private key, so it has no recovery phrase. '
          'Keep a safe copy of that key.');
      return;
    }
    final ctrl = TextEditingController();
    final phrase = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Check your recovery phrase'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Type the words you wrote down. They are checked on this phone against your '
              'wallet address and are not stored or sent anywhere.'),
          const SizedBox(height: 12),
          TextField(
            controller: ctrl,
            autocorrect: false,
            enableSuggestions: false,
            minLines: 3,
            maxLines: 4,
            decoration: const InputDecoration(labelText: 'Recovery phrase'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Check')),
        ],
      ),
    ).whenComplete(ctrl.dispose);
    if (phrase == null || phrase.trim().isEmpty || !mounted) return;
    final ok = WalletService.phraseMatches(record, phrase);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(ok ? Icons.check_circle : Icons.error_outline,
            color: ok ? Colors.greenAccent : Theme.of(ctx).colorScheme.error, size: 44),
        title: Text(ok ? 'Your backup is correct' : 'That phrase does not match'),
        content: Text(ok
            ? 'These words restore this wallet. Keep them offline and private.'
            : 'It does not lead to this wallet\'s address. Check spelling and word order. If your '
                'backup is wrong, move your funds to a new wallet while you still have the device.'),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }

  Future<void> _eraseAll() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Erase CheeseKeeper and remove wallet?'),
        content: const Text('The key inside the device is destroyed and the wallet is removed from '
            'this phone. Only your recovery phrase can restore the funds afterwards.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Erase')),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    final password = await askPassword(context, title: 'Confirm with password', action: 'Erase');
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
        record: session.record!,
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
    final session = context.watch<WalletSession>();
    final record = session.record;
    final info = dm.info;
    final theme = Theme.of(context);
    final current = ChainService.network;

    Widget netOption(String key, String title, String sub) => RadioListTile<String>(
          value: key,
          enabled: !_busy,
          title: Text(title),
          subtitle: Text(sub, style: theme.textTheme.bodySmall),
          contentPadding: EdgeInsets.zero,
          dense: true,
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: AbsorbPointer(
        absorbing: _busy,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (_busy) const LinearProgressIndicator(),
          SectionCard(title: 'NETWORK', icon: Icons.hub_outlined, children: [
            Row(children: [const Text('Current: '), NetworkChip(current)]),
            const SizedBox(height: 8),
            RadioGroup<String>(
              groupValue: _netKey,
              onChanged: (v) => _pickNetwork(v!),
              child: Column(children: [
                netOption('sepolia', 'Sepolia testnet', 'Free test ETH from faucets. Recommended to start.'),
                netOption('mainnet', 'Ethereum mainnet', 'Real funds.'),
                netOption('local', 'Local dev chain', 'Ganache / Hardhat / Anvil on your PC.'),
                netOption('custom', 'Custom node', 'Any EVM chain; its chain id is read from the node.'),
              ]),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _rpc,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'RPC URL',
                helperText: _netKey == 'local'
                    ? 'Phone on Wi-Fi: http://<your PC IP>:8545 · emulator: http://10.0.2.2:8545'
                    : 'Public node by default; you can use your own (Infura, Alchemy…). https only.',
                helperMaxLines: 3,
              ),
            ),
            const SizedBox(height: 12),
            ElevatedButton(onPressed: _applyNetwork, child: const Text('Connect & verify chain')),
            if (_netResult != null) ...[const SizedBox(height: 12), MessageBanner(_netResult!, isError: _netError)],
          ]),
          SectionCard(title: 'DEVICE', icon: Icons.memory, children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(dm.isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
                  color: dm.isConnected ? Colors.greenAccent : null),
              title: Text(record?.deviceName ?? dm.deviceName ?? 'CheeseKeeper'),
              subtitle: Text([
                if (info != null) 'Firmware ${info.firmware} · protocol ${info.protocol}',
                if (info != null) 'Wrong passwords: ${info.failures} of ${info.maxFailures}',
                if (info == null) 'Not connected',
              ].join('\n')),
            ),
            if (record != null)
              DetailRow('Fingerprint', record.deviceFingerprint,
                  mono: true, sub: dm.isSimulator ? null : 'Shown on the device\'s screen (if fitted) and serial console'),
            const SizedBox(height: 8),
            if (dm.isConnected)
              OutlinedButton(onPressed: () => dm.disconnect(), child: const Text('Disconnect'))
            else
              OutlinedButton(
                onPressed: () async {
                  try {
                    await _client();
                  } catch (e) {
                    _snack(e.toString());
                  }
                },
                child: const Text('Connect'),
              ),
          ]),
          SectionCard(title: 'SECURITY', icon: Icons.shield_outlined, children: [
            OutlinedButton.icon(
              onPressed: _checkPhrase,
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('Check my recovery phrase backup'),
            ),
            const SizedBox(height: 12),
            Row(children: [
              const Expanded(child: Text('Auto-lock after')),
              DropdownButton<int>(
                value: session.autoLock.inMinutes,
                items: [
                  for (final m in WalletSession.autoLockChoices)
                    DropdownMenuItem(value: m, child: Text(m == 60 ? '1 hour' : '$m min')),
                ],
                onChanged: (m) => session.setAutoLock(Duration(minutes: m!)),
              ),
            ]),
            const SizedBox(height: 4),
            OutlinedButton.icon(
              onPressed: () {
                session.lock();
                Navigator.of(context).pushNamedAndRemoveUntil('/', (_) => false);
              },
              icon: const Icon(Icons.lock_outline),
              label: const Text('Lock now'),
            ),
            if (record != null && record.iterations < defaultKdfIterations) ...[
              const SizedBox(height: 12),
              const MessageBanner('This wallet uses fewer password-hashing rounds than recommended. '
                  'Set it up again from your recovery phrase to upgrade.'),
            ],
          ]),
          SectionCard(title: 'DANGER ZONE', icon: Icons.warning_amber_rounded, children: [
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: theme.colorScheme.error),
              onPressed: _eraseAll,
              icon: const Icon(Icons.delete_forever_outlined),
              label: const Text('Erase device & remove wallet'),
            ),
          ]),
          const SizedBox(height: 8),
          Text(
            'Your key lives only in the CheeseKeeper, encrypted under your password. The phone '
            'talks to it over an encrypted, authenticated channel, and the device erases itself '
            'after ${info?.maxFailures ?? 10} wrong passwords.',
            style: theme.textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ]),
      ),
    );
  }
}
