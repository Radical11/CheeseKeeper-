import 'package:flutter/material.dart';

import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/transaction_service.dart';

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
    final local = await TransactionService.list();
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
    return Scaffold(
      appBar: AppBar(title: const Text('History')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: _txs.isEmpty
            ? ListView(children: [
                const SizedBox(height: 120),
                Center(child: _loading ? const CircularProgressIndicator() : const Text('No transactions yet')),
              ])
            : ListView.builder(
                padding: const EdgeInsets.all(12),
                itemCount: _txs.length,
                itemBuilder: (_, i) => TransactionTile(tx: _txs[i]),
              ),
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
      'Success' => Colors.greenAccent,
      'Failed' => Colors.redAccent,
      _ => Colors.orangeAccent,
    };
    final to = tx.to.length > 14 ? '${tx.to.substring(0, 8)}…${tx.to.substring(tx.to.length - 4)}' : tx.to;
    final t = tx.timestamp.toLocal();
    final when = '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return Card(
      child: ListTile(
        leading: Icon(Icons.north_east, color: color),
        title: Text('-${EthUnits.formatEther(tx.valueWei)} ETH'),
        subtitle: Text('To $to\n$when', style: const TextStyle(fontSize: 12)),
        isThreeLine: true,
        trailing: Text(tx.status, style: TextStyle(color: color, fontWeight: FontWeight.w600)),
        onTap: () => showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Transaction'),
            content: SelectableText('Hash: ${tx.hash}\nTo: ${tx.to}\nStatus: ${tx.status}'),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
          ),
        ),
      ),
    );
  }
}
