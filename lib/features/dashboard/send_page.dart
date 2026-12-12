// Sending: the phone builds the transaction (nonce, gas, EIP-1559 fees),
// shows exactly what will be signed, then the CheeseKeeper signs it after
// the password check and a button press. The phone never holds the key.
import 'package:barcode_scan2/barcode_scan2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../../core/chain/payment_request.dart';
import '../../core/chain/units.dart';
import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/payment_service.dart';
import '../../core/services/portfolio.dart';
import '../../core/state/wallet_session.dart';
import '../../core/utils/validators.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/fun.dart';
import '../../widgets/keeper.dart';

/// Lets other screens open Send with an asset, recipient or amount filled in.
class SendIntent {
  const SendIntent({this.tokenAddress, this.to, this.amount});
  final String? tokenAddress; // null = the network's coin
  final String? to;
  final BigInt? amount;
}

final sendIntent = ValueNotifier<SendIntent?>(null);

class SendPage extends StatefulWidget {
  const SendPage({super.key});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  final _to = TextEditingController();
  final _amount = TextEditingController();
  List<AssetBalance> _assets = [];
  String _assetKey = 'native';
  List<FeeOption>? _fees;
  FeeSpeed _speed = FeeSpeed.normal;
  String? _error;
  String? _status;
  bool _busy = false;
  bool _loading = true;
  bool _maxMode = false; // "send everything": recomputed with fresh fees at review

  AssetBalance? get _asset {
    for (final a in _assets) {
      if (a.key == _assetKey) return a;
    }
    return _assets.isEmpty ? null : _assets.first;
  }

  @override
  void initState() {
    super.initState();
    sendIntent.addListener(_applyIntent);
    _load().then((_) => _applyIntent());
  }

  @override
  void dispose() {
    sendIntent.removeListener(_applyIntent);
    _to.dispose();
    _amount.dispose();
    super.dispose();
  }

  void _applyIntent() {
    final i = sendIntent.value;
    if (i == null || !mounted) return;
    sendIntent.value = null;
    setState(() {
      _assetKey = i.tokenAddress?.toLowerCase() ?? 'native';
      if (i.to != null) _to.text = i.to!;
      if (i.amount != null) _amount.text = Units.plain(i.amount!, _asset?.decimals ?? 18);
      _error = null;
    });
  }

  Future<void> _load() async {
    final address = context.read<WalletSession>().address;
    if (address == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final assets = await Portfolio.load(address);
      final fees = await ChainService.feeOptions();
      if (!mounted) return;
      setState(() {
        _assets = assets;
        _fees = fees;
        if (!_assets.any((a) => a.key == _assetKey)) _assetKey = 'native';
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  bool get _canScan =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _scan() async {
    try {
      final result = await BarcodeScanner.scan();
      final text = result.rawContent.trim();
      if (text.isEmpty) return;
      _applyRequest(PaymentRequest.parse(text));
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      setState(() => _error = 'Camera unavailable: $e');
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return;
    try {
      _applyRequest(PaymentRequest.parse(text));
    } on FormatException {
      setState(() => _to.text = text);
    }
  }

  void _applyRequest(PaymentRequest r) {
    final net = ChainService.network;
    if (r.chainId != null && r.chainId != net.chainId) {
      setState(() => _error = 'This payment request is for chain ${r.chainId}, but the wallet is on '
          '${net.name} (${net.chainId}). Switch network in Settings first.');
      return;
    }
    String key = 'native';
    if (r.token != null) {
      key = r.token!.toLowerCase();
      if (!_assets.any((a) => a.key == key)) {
        setState(() => _error = 'This request is for a token you have not added '
            '(${shortAddress(r.token!)}). Add it on the Wallet tab first.');
        return;
      }
    }
    setState(() {
      _error = null;
      _assetKey = key;
      _to.text = r.to;
      if (r.amount != null) _amount.text = Units.plain(r.amount!, _asset?.decimals ?? 18);
    });
  }

  FeeOption? get _fee => _fees?.firstWhere((f) => f.speed == _speed);

  int get _gasGuess => (_asset?.isNative ?? true) ? 21000 : 65000;

  Future<void> _max() async {
    final asset = _asset;
    final fee = _fee;
    final from = context.read<WalletSession>().address!;
    if (asset == null || asset.balance == null) return;
    if (!asset.isNative) {
      setState(() => _amount.text = Units.plain(asset.balance!, asset.decimals));
      return;
    }
    if (fee == null) return;
    final to = Validators.addressProblem(_to.text) == null ? _to.text.trim() : from;
    try {
      final max = await ChainService.maxSendable(from, to, fee);
      setState(() {
        _amount.text = Units.plain(max, 18);
        _maxMode = true;
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _review() async {
    final session = context.read<WalletSession>();
    final asset = _asset;
    if (asset == null) return;
    setState(() => _error = null);
    final to = _to.text.trim();
    final addrProblem = Validators.addressProblem(to);
    if (addrProblem != null) return setState(() => _error = addrProblem);
    if (to.toLowerCase() == session.address!.toLowerCase()) {
      return setState(() => _error = 'That is your own address.');
    }
    if (asset.token != null && to.toLowerCase() == asset.token!.address.toLowerCase()) {
      return setState(() => _error = 'That is the token contract itself: tokens sent there are lost.');
    }
    BigInt amount;
    try {
      amount = Units.parse(_amount.text, asset.decimals);
    } on FormatException catch (e) {
      return setState(() => _error = e.message);
    }
    if (amount <= BigInt.zero) return setState(() => _error = 'Enter an amount above 0.');

    setState(() {
      _busy = true;
      _status = 'Preparing the transaction…';
    });
    try {
      final fees = await ChainService.feeOptions();
      if (_maxMode && asset.isNative) {
        // Fees move between blocks: recompute "everything" with the fresh ones.
        amount = await ChainService.maxSendable(
            session.address!, to, fees.firstWhere((f) => f.speed == _speed));
        if (amount <= BigInt.zero) throw ChainException('Not enough ETH to pay the network fee.');
        _amount.text = Units.plain(amount, 18);
      }
      final tx = await ChainService.prepare(
        from: session.address!,
        to: EthereumAddress.fromHex(to).hexEip55,
        amount: amount,
        token: asset.token,
        speed: _speed,
        fees: fees,
      );
      if (!mounted) return;
      setState(() {
        _fees = fees;
        _status = null;
      });
      final password = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _ReviewSheet(tx: tx),
      );
      if (password == null || !mounted) return;
      await _sign(tx, password);
    } on CkDeviceException catch (e) {
      if (!mounted) return;
      if (e.code == 'cooling_off') {
        await _showCooling(e);
      } else {
        setState(() => _error = e.message);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  // Chains the device names itself (firmware ck_eth.cpp); elsewhere its
  // screen calls the native currency "coin".
  static const _deviceChains = {1, 11155111, 17000, 1337, 31337};

  Future<void> _sign(PreparedTx tx, String password) async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final record = session.record!;
    setState(() => _status = 'Connecting to your CheeseKeeper…');
    await dm.connectSaved(record.deviceId, record.deviceIdentity, record.pairingKey);
    if (!mounted) return;
    final known = tx.token == null || tx.token!.builtIn;
    final amount = known
        ? '${Units.plain(tx.amount, tx.decimals)} ${tx.token != null ? tx.symbol : _deviceChains.contains(tx.network.chainId) ? 'ETH' : 'coin'}'
        : 'UNKNOWN TOKEN: ${tx.amount} units';
    final prompt = ButtonPrompt(context,
        action: 'sign this payment',
        check: '$amount\nto ${screenAddress(EthereumAddress.fromHex(tx.to).hexEip55)}',
        onCancel: () => dm.client.cancel());
    final sent = await PaymentService.signAndSend(
      client: dm.client,
      record: record,
      password: password,
      tx: tx,
      onStage: (s) {
        if (!mounted) return;
        setState(() => _status = switch (s) {
              PaymentStage.checkingNetwork => 'Checking the network…',
              PaymentStage.waitingForDevice => 'Checking your password on the device…',
              PaymentStage.broadcasting => 'Broadcasting…',
            });
      },
      onButton: (ms) {
        if (mounted) setState(() => _status = 'Press the button on your CheeseKeeper…');
        prompt.show(ms);
      },
    ).whenComplete(prompt.close);
    _amount.clear();
    _maxMode = false;
    if (!mounted) return;
    celebrate(context);
    awardHat(context, KeeperHat.party);
    await _showSent(sent);
    _load();
  }

  // The device holds back a first payment to a new address (cooling-off).
  Future<void> _showCooling(CkDeviceException e) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: const Keeper(size: 104, mood: KeeperMood.sleepy),
          title: const Text('Cooling-off'),
          content: Text('${e.message}\n\nThe delay protects you if someone talks you into paying '
              'a new address in a hurry. You can change it in Settings.'),
          actions: [ElevatedButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );

  Future<void> _showSent(WalletTransaction tx) {
    final net = ChainService.network;
    final url = net.txUrl(tx.hash);
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Keeper(size: 104, mood: KeeperMood.happy),
        title: const Text('Payment sent'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${Units.format(tx.amount, tx.decimals)} ${tx.symbol} to ${shortAddress(tx.to)}',
              textAlign: TextAlign.center),
          const SizedBox(height: 12),
          Text('It is confirmed once the network includes it in a block, usually within a minute. '
              'History shows its status.',
              textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodyMedium),
          const SizedBox(height: 12),
          SelectableText(tx.hash, style: const TextStyle(fontFamily: 'monospace', fontSize: 11)),
        ]),
        actions: [
          if (url != null) TextButton(onPressed: () => openExternal(ctx, url), child: const Text('View on explorer')),
          TextButton(onPressed: () => copyText(ctx, tx.hash, what: 'Transaction hash'), child: const Text('Copy hash')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final net = ChainService.network;
    final asset = _asset;
    final fee = _fee;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Send'),
        actions: const [Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip())],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          Row(children: [NetworkChip(net), const Spacer(), if (_loading) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))]),
          const SizedBox(height: 16),
          if (_assets.isNotEmpty)
            DropdownButtonFormField<String>(
              key: ValueKey('asset-${asset?.key}-${_assets.length}'),
              initialValue: asset?.key,
              decoration: const InputDecoration(labelText: 'Asset'),
              items: [
                for (final a in _assets)
                  DropdownMenuItem(
                    value: a.key,
                    child: Text('${a.symbol(net)}   ${a.balance == null ? '' : Units.format(a.balance!, a.decimals)}'),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (k) => setState(() {
                        _assetKey = k ?? 'native';
                        _amount.clear();
                        _maxMode = false;
                      }),
            ),
          const SizedBox(height: 16),
          TextField(
            controller: _to,
            enabled: !_busy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Recipient address',
              hintText: '0x…',
              suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                    tooltip: 'Paste', icon: const Icon(Icons.content_paste), onPressed: _busy ? null : _paste),
                if (_canScan)
                  IconButton(
                      tooltip: 'Scan QR', icon: const Icon(Icons.qr_code_scanner), onPressed: _busy ? null : _scan),
              ]),
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _amount,
            enabled: !_busy,
            onChanged: (_) => _maxMode = false,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: 'Amount${asset == null ? '' : ' (${asset.symbol(net)})'}',
              hintText: '0.0',
              helperText: asset?.balance == null
                  ? null
                  : 'Available: ${Units.format(asset!.balance!, asset.decimals)} ${asset.symbol(net)}',
              suffixIcon: TextButton(onPressed: _busy || _loading ? null : _max, child: const Text('MAX')),
            ),
          ),
          const SizedBox(height: 20),
          Text('Network fee', style: theme.textTheme.bodyMedium),
          const SizedBox(height: 8),
          SegmentedButton<FeeSpeed>(
            segments: const [
              ButtonSegment(value: FeeSpeed.slow, label: Text('Slow')),
              ButtonSegment(value: FeeSpeed.normal, label: Text('Normal')),
              ButtonSegment(value: FeeSpeed.fast, label: Text('Fast')),
            ],
            selected: {_speed},
            onSelectionChanged: _busy ? null : (s) => setState(() => _speed = s.first),
          ),
          if (fee != null) ...[
            const SizedBox(height: 8),
            Text(
              '≈ ${Units.format(fee.expectedPerGas * BigInt.from(_gasGuess), 18, maxFraction: 8)} ${net.symbol}'
              '  ·  ${Units.formatGwei(fee.expectedPerGas)} gwei'
              '${fee.isEip1559 ? '' : ' (legacy)'}',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 24),
          ElevatedButton.icon(
            onPressed: _busy || _loading || asset == null ? null : _review,
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.fact_check_outlined),
            label: Text(_busy ? 'Working…' : 'Review'),
          ),
          if (_status != null) ...[const SizedBox(height: 12), Text(_status!, textAlign: TextAlign.center)],
          if (_error != null) ...[const SizedBox(height: 16), MessageBanner(_error!)],
          if (net.realFunds) ...[
            const SizedBox(height: 16),
            const MessageBanner(
                'Ethereum mainnet: this moves real money. Transactions cannot be reversed. '
                'Check the address on the review screen.'),
          ],
        ]),
      ),
    );
  }
}

/// Shows exactly what will be signed and asks for the password.
bool _deviceHasScreen(BuildContext context) {
  final dm = context.read<DeviceManager>();
  return dm.hello?.display ?? dm.info?.display ?? false;
}

class _ReviewSheet extends StatefulWidget {
  const _ReviewSheet({required this.tx});
  final PreparedTx tx;

  @override
  State<_ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<_ReviewSheet> {
  final _password = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    if (_password.text.isEmpty) return setState(() => _error = 'Enter your password.');
    Navigator.pop(context, _password.text);
  }

  @override
  Widget build(BuildContext context) {
    final tx = widget.tx;
    final theme = Theme.of(context);
    final net = tx.network;
    final total = tx.token == null ? tx.amount + tx.maxFeeWei : null;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Text('Review payment', style: theme.textTheme.titleLarge),
            const Spacer(),
            NetworkChip(net),
          ]),
          const SizedBox(height: 16),
          Center(
            child: Text('${Units.format(tx.amount, tx.decimals, maxFraction: tx.decimals)} ${tx.symbol}',
                style: theme.textTheme.displayLarge?.copyWith(fontSize: 30)),
          ),
          const SizedBox(height: 16),
          DetailRow('To', tx.to, mono: true),
          if (tx.token != null) DetailRow('Token contract', tx.token!.address, mono: true, sub: tx.token!.name),
          DetailRow('Network', '${net.name} (chain ${net.chainId})'),
          DetailRow('Network fee', '≈ ${Units.format(tx.expectedFeeWei, 18, maxFraction: 8)} ${net.symbol}',
              sub: 'at most ${Units.format(tx.maxFeeWei, 18, maxFraction: 8)} ${net.symbol} · gas ${tx.gasLimit}'),
          if (total != null)
            DetailRow('Total at most', '${Units.format(total, 18, maxFraction: 8)} ${net.symbol}', emphasis: true),
          DetailRow('Nonce', '${tx.nonce}'),
          const SizedBox(height: 12),
          KeeperSays(
            _deviceHasScreen(context)
                ? 'Next I show this payment on the device, read from the payment itself. Same amount '
                    'and the full address there? Then sign on the device. Anything odd: say no.'
                : 'Your CheeseKeeper has no screen, so check here: is the recipient right'
                    '${tx.token != null ? ', and the token contract the one you expect' : ''}? '
                    'After your password, press the button on the device to sign.',
            mood: KeeperMood.watching,
            size: 60,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _password,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Password'),
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null) ...[const SizedBox(height: 8), Text(_error!, style: TextStyle(color: theme.colorScheme.error))],
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: _submit,
            icon: const Icon(Icons.verified_user_outlined),
            label: const Text('Sign with CheeseKeeper'),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        ]),
      ),
    );
  }
}
