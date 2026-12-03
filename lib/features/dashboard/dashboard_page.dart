import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/transaction_service.dart';
import '../../core/state/wallet_session.dart';
import '../../widgets/device_widgets.dart';
import '../navigation/main_nav_shell.dart';
import 'history_page.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  BigInt? _balance;
  ChainStatus? _chain;
  String? _error;
  List<WalletTransaction> _recent = [];
  bool _loading = true;
  bool _funding = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final address = context.read<WalletSession>().address;
    if (address == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final chain = await ChainService.status();
      final bal = await ChainService.balanceWei(address);
      final txs = await TransactionService.refreshStatuses();
      if (!mounted) return;
      setState(() {
        _chain = chain;
        _balance = bal;
        _recent = txs.take(5).toList();
      });
    } catch (e) {
      final txs = await TransactionService.list();
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _recent = txs.take(5).toList();
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _fund() async {
    final address = context.read<WalletSession>().address!;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _funding = true);
    try {
      await ChainService.requestTestEth(address);
      messenger.showSnackBar(const SnackBar(content: Text('10 test ETH received')));
      await _load();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.toString())));
    } finally {
      if (mounted) setState(() => _funding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final address = context.watch<WalletSession>().address ?? '';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Wallet'),
        actions: const [Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip())],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: [
                theme.colorScheme.primary.withValues(alpha: 0.18),
                theme.colorScheme.secondary.withValues(alpha: 0.08),
              ], begin: Alignment.topLeft, end: Alignment.bottomRight),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: theme.colorScheme.primary.withValues(alpha: 0.3)),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Text('Balance', style: theme.textTheme.bodyMedium),
                const Spacer(),
                if (_chain != null)
                  Chip(
                    label: Text(_chain!.networkName, style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                  ),
              ]),
              const SizedBox(height: 8),
              _loading && _balance == null
                  ? const SizedBox(height: 40, child: Center(child: LinearProgressIndicator()))
                  : Text(
                      _balance == null ? '—' : '${EthUnits.formatEther(_balance!)} ETH',
                      style: theme.textTheme.displayLarge,
                    ),
              const SizedBox(height: 12),
              InkWell(
                onTap: () {
                  Clipboard.setData(ClipboardData(text: address));
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Address copied')));
                },
                child: Row(children: [
                  Flexible(
                    child: Text(address,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                  ),
                  const SizedBox(width: 6),
                  const Icon(Icons.copy, size: 14),
                ]),
              ),
            ]),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            MessageBanner('$_error\nSet the node URL in Settings.'),
          ],
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: () => MainNavShell.goTo(context, MainNavShell.send),
                icon: const Icon(Icons.send),
                label: const Text('Send'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => MainNavShell.goTo(context, MainNavShell.receive),
                icon: const Icon(Icons.qr_code_2),
                label: const Text('Receive'),
              ),
            ),
          ]),
          if (_chain?.isLocalDevChain ?? false) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: _funding ? null : _fund,
              icon: const Icon(Icons.water_drop_outlined),
              label: Text(_funding ? 'Requesting…' : 'Get 10 test ETH (local dev chain)'),
            ),
          ],
          const SizedBox(height: 20),
          Row(children: [
            Text('Recent activity', style: theme.textTheme.titleMedium),
            const Spacer(),
            TextButton(
                onPressed: () => MainNavShell.goTo(context, MainNavShell.history), child: const Text('All')),
          ]),
          if (_recent.isEmpty)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('No transactions yet')))
          else
            for (final tx in _recent) TransactionTile(tx: tx),
        ]),
      ),
    );
  }
}
