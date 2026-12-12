import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/chain/erc20.dart';
import '../../core/chain/units.dart';
import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/portfolio.dart';
import '../../core/services/token_service.dart';
import '../../core/services/transaction_service.dart';
import '../../core/state/wallet_session.dart';
import '../../core/utils/validators.dart';
import '../../theme.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/fun.dart';
import '../../widgets/keeper.dart';
import '../../widgets/signing_log_alert.dart';
import '../metamask/metamask_page.dart';
import '../navigation/main_nav_shell.dart';
import 'history_page.dart';
import 'send_page.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> with KeeperChatter {
  List<AssetBalance> _assets = [];
  String? _error;
  List<WalletTransaction> _recent = [];
  bool _loading = true;
  bool _funding = false;
  int _tip = -1; // which tip the Keeper is on after a poke (-1: a greeting)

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
      await ChainService.status();
      final assets = await Portfolio.load(address);
      final txs = await TransactionService.refreshStatuses();
      if (!mounted) return;
      setState(() {
        _assets = assets;
        _recent = txs.take(5).toList();
      });
    } catch (e) {
      final txs = await TransactionService.list(chainId: ChainService.network.chainId);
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
      if (mounted) celebrate(context);
      messenger.showSnackBar(const SnackBar(content: Text('10 test ETH received')));
      await _load();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.toString())));
    } finally {
      if (mounted) setState(() => _funding = false);
    }
  }

  Future<void> _addToken() async {
    final added = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const _AddTokenSheet(),
    );
    if (added == true) _load();
  }

  Future<void> _tokenMenu(AssetBalance a) async {
    final net = ChainService.network;
    final t = a.token!;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(t.name ?? t.symbol),
            subtitle: Text(t.address, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
          ),
          ListTile(leading: const Icon(Icons.send), title: Text('Send ${t.symbol}'), onTap: () => Navigator.pop(ctx, 'send')),
          if (net.addressUrl(t.address) != null)
            ListTile(
                leading: const Icon(Icons.open_in_new),
                title: const Text('View contract on explorer'),
                onTap: () => Navigator.pop(ctx, 'explorer')),
          ListTile(
              leading: const Icon(Icons.visibility_off_outlined),
              title: const Text('Hide token'),
              onTap: () => Navigator.pop(ctx, 'hide')),
        ]),
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case 'send':
        sendIntent.value = SendIntent(tokenAddress: t.address);
        MainNavShell.goTo(context, MainNavShell.send);
      case 'explorer':
        openExternal(context, net.addressUrl(t.address)!);
      case 'hide':
        await TokenService.remove(net.chainId, t);
        _load();
    }
  }

  /// What the Keeper says above the balance.
  String _line(BigInt? eth) {
    final net = ChainService.network;
    if (_error != null) return "I can't reach the network. Pull down to try again.";
    if (_loading && _assets.isEmpty) return 'Counting your cheese…';
    if (keeperSaid != null) return keeperSaid!;
    if (_tip >= 0) return keeperTips[_tip % keeperTips.length];
    if (eth == BigInt.zero && (net.isLocal || net.faucet != null)) return 'Empty cellar! Free test ETH is below.';
    return '${greeting()} All locked up tight.';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = context.watch<WalletSession>();
    final address = session.address ?? '';
    final net = ChainService.network;
    final eth = _assets.isEmpty ? null : _assets.first.balance;
    final mood = _loading ? KeeperMood.thinking : (_error != null ? KeeperMood.sleepy : KeeperMood.idle);
    return Scaffold(
      appBar: AppBar(
        title: const Wordmark(),
        actions: const [Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip())],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          const SigningLogAlert(),
          // The Keeper peeks over the top of the balance card (the card is
          // painted after it, over its bottom) and says hello; poke it for tips.
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 18, top: 4),
                child: Align(
                  alignment: Alignment.bottomRight,
                  child: SpeechBubble(_line(eth), tailSide: AxisDirection.right),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 14),
              child: SizedBox(
                width: 116,
                height: 74,
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  maxHeight: 116 / KeeperPainter.aspect,
                  child: Keeper(
                    size: 116,
                    mood: mood,
                    playful: true,
                    onPoke: () => setState(() {
                      hushKeeper();
                      _tip++;
                    }),
                    onPlay: onKeeperPlay,
                    onHold: () => showKeeperCloset(context),
                  ),
                ),
              ),
            ),
          ]),
          Column(children: [
            Container(
              padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
              decoration: BoxDecoration(
                color: CkColors.rind,
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: CkColors.rindEdge),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  NetworkChip(net),
                  const Spacer(),
                  if (_loading) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                ]),
                const SizedBox(height: 18),
                Text('${net.symbol} balance', style: theme.textTheme.bodyMedium),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: eth == null ? '—' : Units.format(eth, 18)),
                      TextSpan(
                        text: ' ${net.symbol}',
                        style: const TextStyle(fontSize: 20, color: CkColors.parchment, letterSpacing: 0),
                      ),
                    ]),
                    style: theme.textTheme.displayLarge
                        ?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                  ),
                ),
                const SizedBox(height: 16),
                Row(children: [
                  Flexible(child: AddressPill(address)),
                  const Spacer(),
                  if (net.addressUrl(address) != null)
                    IconButton(
                      tooltip: 'View on block explorer',
                      onPressed: () => openExternal(context, net.addressUrl(address)!),
                      icon: const Icon(Icons.open_in_new, size: 18),
                    ),
                ]),
              ]),
            ),
          ]),
          if (_error != null) ...[
            const SizedBox(height: 12),
            MessageBanner('$_error'),
          ],
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: Squishy(
                child: ElevatedButton.icon(
                  onPressed: () => MainNavShell.goTo(context, MainNavShell.send),
                  icon: const Icon(Icons.north_east),
                  label: const Text('Send'),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Squishy(
                child: OutlinedButton.icon(
                  onPressed: () => MainNavShell.goTo(context, MainNavShell.receive),
                  icon: const Icon(Icons.south_west),
                  label: const Text('Receive'),
                ),
              ),
            ),
          ]),
          const SizedBox(height: 10),
          Squishy(
            child: OutlinedButton.icon(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MetaMaskPage())),
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Use with MetaMask'),
            ),
          ),
          if (net.isLocal) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: _funding ? null : _fund,
              icon: const Icon(Icons.water_drop_outlined),
              label: Text(_funding ? 'Requesting…' : 'Get 10 test ETH (local dev chain)'),
            ),
          ] else if (net.faucet != null && (eth ?? BigInt.zero) == BigInt.zero) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => openExternal(context, net.faucet!),
              icon: const Icon(Icons.water_drop_outlined),
              label: Text('Get free ${net.name} ETH from a faucet'),
            ),
          ],
          const SizedBox(height: 20),
          Row(children: [
            Text('Assets', style: theme.textTheme.titleMedium),
            const Spacer(),
            TextButton.icon(onPressed: _addToken, icon: const Icon(Icons.add, size: 18), label: const Text('Add token')),
          ]),
          Card(
            margin: EdgeInsets.zero,
            child: Column(children: [
              for (final a in _assets)
                ListTile(
                  leading: _AssetIcon(a.symbol(net)),
                  title: Text(a.symbol(net), style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(a.isNative ? net.name : (a.token!.name ?? shortAddress(a.token!.address))),
                  trailing: Text(
                    a.balance == null ? '—' : Units.format(a.balance!, a.decimals),
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                  onTap: a.isNative
                      ? () {
                          sendIntent.value = const SendIntent();
                          MainNavShell.goTo(context, MainNavShell.send);
                        }
                      : () => _tokenMenu(a),
                ),
              if (_assets.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(_loading ? 'Loading…' : 'Balances unavailable', style: theme.textTheme.bodyMedium),
                ),
            ]),
          ),
          const SizedBox(height: 20),
          Row(children: [
            Text('Recent activity', style: theme.textTheme.titleMedium),
            const Spacer(),
            TextButton(onPressed: () => MainNavShell.goTo(context, MainNavShell.history), child: const Text('All')),
          ]),
          if (_recent.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Center(child: Text('Nothing has left the cellar yet.', style: theme.textTheme.bodyMedium)),
            )
          else
            for (final tx in _recent) TransactionTile(tx: tx),
        ]),
      ),
    );
  }
}

class _AssetIcon extends StatelessWidget {
  const _AssetIcon(this.symbol);
  final String symbol;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CircleAvatar(
      radius: 19,
      backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.14),
      child: Text(
        symbol.isEmpty ? '?' : symbol.substring(0, symbol.length >= 2 ? 2 : 1),
        style: TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.w700, fontSize: 12),
      ),
    );
  }
}

class _AddTokenSheet extends StatefulWidget {
  const _AddTokenSheet();

  @override
  State<_AddTokenSheet> createState() => _AddTokenSheetState();
}

class _AddTokenSheetState extends State<_AddTokenSheet> {
  final _address = TextEditingController();
  TokenInfo? _found;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _lookup() async {
    final problem = Validators.addressProblem(_address.text);
    if (problem != null) return setState(() => _error = problem);
    setState(() {
      _busy = true;
      _error = null;
      _found = null;
    });
    try {
      final t = await ChainService.tokenInfo(_address.text.trim());
      if (mounted) setState(() => _found = t);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _add() async {
    await TokenService.add(ChainService.network.chainId, _found!);
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('Add a token', style: theme.textTheme.titleLarge),
          const SizedBox(height: 6),
          Text('Paste the ERC-20 contract address on ${ChainService.network.name}. Anyone can create a '
              'token with any name, so only add contracts from a source you trust.',
              style: theme.textTheme.bodyMedium),
          const SizedBox(height: 16),
          TextField(
            controller: _address,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'Contract address', hintText: '0x…'),
            onSubmitted: (_) => _lookup(),
          ),
          const SizedBox(height: 12),
          if (_found == null)
            ElevatedButton(
              onPressed: _busy ? null : _lookup,
              child: _busy
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Look up'),
            )
          else ...[
            Card(
              child: ListTile(
                leading: _AssetIcon(_found!.symbol),
                title: Text('${_found!.symbol}${_found!.name != null ? ' · ${_found!.name}' : ''}'),
                subtitle: Text('${_found!.decimals} decimals\n${_found!.address}',
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11)),
                isThreeLine: true,
              ),
            ),
            const SizedBox(height: 8),
            ElevatedButton(onPressed: _add, child: Text('Add ${_found!.symbol}')),
          ],
          if (_error != null) ...[const SizedBox(height: 12), MessageBanner(_error!)],
        ]),
      ),
    );
  }
}
