import 'package:flutter/material.dart';

import '../../core/chain/units.dart';
import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/transaction_service.dart';
import '../../theme.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/keeper.dart';

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  List<WalletTransaction> _txs = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final local = await TransactionService.list(chainId: ChainService.network.chainId);
    if (mounted) setState(() => _txs = local);
    final refreshed = await TransactionService.refreshStatuses();
    if (mounted) {
      setState(() {
        _txs = refreshed;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final net = ChainService.network;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('History')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(12), children: [
          Row(children: [
            NetworkChip(net),
            const Spacer(),
            if (_loading) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          ]),
          const SizedBox(height: 8),
          Text('Payments sent from this phone. Incoming payments show up in your balance; '
              'see them all on the block explorer.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          if (_txs.isEmpty && !_loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
              child: Column(children: [
                const Keeper(size: 132, mood: KeeperMood.sleepy),
                const SizedBox(height: 16),
                Text('Nothing has left the cellar yet', style: theme.textTheme.titleMedium),
                const SizedBox(height: 6),
                Text('Payments you send from this phone show up here.',
                    textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
              ]),
            ),
          for (final tx in _txs) TransactionTile(tx: tx),
        ]),
      ),
    );
  }
}

class TransactionTile extends StatelessWidget {
  const TransactionTile({super.key, required this.tx});
  final WalletTransaction tx;

  @override
  Widget build(BuildContext context) {
    final color = switch (tx.status) {
      'Success' => CkColors.chive,
      'Failed' => CkColors.wax,
      _ => CkColors.cheddar,
    };
    final t = tx.timestamp.toLocal();
    final when = '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final amount = '-${Units.format(tx.amount, tx.decimals)} ${tx.symbol}';
    return Card(
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: color.withValues(alpha: 0.15),
          child: Icon(tx.status == 'Failed' ? Icons.error_outline : Icons.north_east, color: color, size: 20),
        ),
        title: Text(amount, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text('To ${shortAddress(tx.to)} · $when', style: const TextStyle(fontSize: 12)),
        trailing: Text(tx.status, style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 12)),
        onTap: () => _details(context),
      ),
    );
  }

  void _details(BuildContext context) {
    final net = ChainService.network;
    final url = net.chainId == tx.chainId ? net.txUrl(tx.hash) : null;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Payment'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            DetailRow('Amount', '${Units.format(tx.amount, tx.decimals, maxFraction: tx.decimals)} ${tx.symbol}'),
            DetailRow('To', tx.to, mono: true),
            if (tx.token != null) DetailRow('Token', tx.token!, mono: true),
            DetailRow('Status', tx.status),
            if (tx.feeWei != null) DetailRow('Fee (est.)', '${Units.format(tx.feeWei!, 18, maxFraction: 8)} ETH'),
            if (tx.nonce != null) DetailRow('Nonce', '${tx.nonce}'),
            DetailRow('Chain', '${tx.chainId}'),
            DetailRow('Hash', tx.hash, mono: true),
          ]),
        ),
        actions: [
          if (url != null) TextButton(onPressed: () => openExternal(ctx, url), child: const Text('Explorer')),
          TextButton(onPressed: () => copyText(ctx, tx.hash, what: 'Hash'), child: const Text('Copy hash')),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }
}
