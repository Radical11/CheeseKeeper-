import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../../core/chain/erc20.dart';
import '../../core/chain/networks.dart';
import '../../core/chain/tx_policy.dart';
import '../../core/chain/units.dart';
import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/models/transaction.dart';
import '../../core/qr/eth_qr.dart';
import '../../core/qr/ur.dart';
import '../../core/services/metamask_service.dart';
import '../../core/services/transaction_service.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../theme.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/keeper.dart';
import 'qr_scan_page.dart';

/// How a payment reads, from the app's own decoding of the transaction.
class PaymentText {
  PaymentText(TxSummary s) {
    final chain = s.chainId.toInt();
    network = Networks.byChainId(chain)?.name ?? 'Chain $chain';
    if (s.token) {
      final t = (Erc20.builtIn[chain] ?? const []).where((t) => t.address.toLowerCase() == s.to).firstOrNull;
      known = t != null;
      amount = t != null ? '${Units.format(s.amount, t.decimals, maxFraction: t.decimals)} ${t.symbol}' : 'UNKNOWN TOKEN: ${s.amount} units';
      deviceAmount = t != null ? '${Units.plain(s.amount, t.decimals)} ${t.symbol}' : 'UNKNOWN TOKEN: ${s.amount} units';
    } else {
      final symbol = Networks.byChainId(chain)?.symbol ?? 'ETH';
      amount = '${Units.format(s.amount, 18, maxFraction: 18)} $symbol';
      deviceAmount = '${Units.plain(s.amount, 18)} ETH';
    }
    recipient = EthereumAddress.fromHex(s.recipient).hexEip55;
  }

  late final String network;
  late final String amount;
  late final String deviceAmount; // as the device screen writes it
  late final String recipient;
  bool known = true;
}

/// Use the CheeseKeeper as MetaMask's hardware wallet, over QR codes.
class MetaMaskPage extends StatefulWidget {
  const MetaMaskPage({super.key});

  @override
  State<MetaMaskPage> createState() => _MetaMaskPageState();
}

class _MetaMaskPageState extends State<MetaMaskPage> {
  String? _status;
  bool _busy = false;

  Future<void> _addKey() async {
    final session = context.read<WalletSession>();
    final record = session.record!;
    final ctrl = TextEditingController();
    final phrase = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Connect MetaMask'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('MetaMask lists your account from its public account key, which this wallet '
              'did not keep at setup. Enter your recovery phrase once to work it out. The phrase '
              'is checked against your address and not stored.'),
          const SizedBox(height: 12),
          TextField(
            controller: ctrl,
            autocorrect: false,
            enableSuggestions: false,
            minLines: 2,
            maxLines: 3,
            decoration: const InputDecoration(labelText: 'Recovery phrase (12 or 24 words)'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Continue')),
        ],
      ),
    );
    ctrl.dispose();
    if (phrase == null || phrase.trim().isEmpty) return;
    try {
      session.setWallet(await WalletService.addAccountKey(record, phrase));
    } catch (e) {
      if (mounted) await _refused(e is StateError ? e.message : e.toString());
    }
  }

  Future<void> _scan() async {
    final ur = await Navigator.of(context).push<UR>(MaterialPageRoute(builder: (_) => const UrScanPage()));
    if (ur == null || !mounted) return;
    final record = context.read<WalletSession>().record!;
    final EthSignRequest request;
    final TxSummary summary;
    try {
      request = EthSignRequest.fromUR(ur);
      summary = MetaMaskService.check(record, request);
    } on UrException catch (e) {
      return _refused(e.message);
    } on MetaMaskRefusal catch (e) {
      return _refused(e.message);
    }
    final text = PaymentText(summary);
    final password = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ReviewSheet(summary: summary, text: text, origin: request.origin),
    );
    if (password == null || !mounted) return;
    await _sign(request, text, password);
  }

  Future<void> _sign(EthSignRequest request, PaymentText text, String password) async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final record = session.record!;
    setState(() {
      _busy = true;
      _status = 'Connecting to your CheeseKeeper…';
    });
    try {
      await dm.connectSaved(record.deviceId, record.deviceIdentity, record.pairingKey);
      if (!mounted) return;
      setState(() => _status = 'Checking your password on the device…');
      final prompt = ButtonPrompt(context,
          action: 'sign this MetaMask payment',
          check: '${text.deviceAmount}\nto ${screenAddress(text.recipient)}',
          onCancel: () => dm.client.cancel());
      final signed = await MetaMaskService.sign(
        client: dm.client,
        record: record,
        password: password,
        request: request,
        onButton: (ms) {
          if (mounted) setState(() => _status = 'Press the button on your CheeseKeeper…');
          prompt.show(ms);
        },
      ).whenComplete(prompt.close);
      final s = signed.summary;
      final token = s.token ? (Erc20.builtIn[s.chainId.toInt()] ?? const []).where((t) => t.address.toLowerCase() == s.to).firstOrNull : null;
      await TransactionService.add(WalletTransaction(
        hash: signed.txHash,
        from: record.address,
        to: text.recipient,
        amount: s.amount,
        timestamp: DateTime.now(),
        status: 'Pending',
        chainId: s.chainId.toInt(),
        symbol: s.token ? (token?.symbol ?? 'TOKEN') : 'ETH',
        decimals: s.token ? (token?.decimals ?? 0) : 18,
        token: s.token ? s.to : null,
        nonce: s.nonce.toInt(),
        feeWei: s.maxFee,
      ));
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => _SignaturePage(signed: signed, text: text)));
    } on CkDeviceException catch (e) {
      if (mounted) await _refused(e.message, cooling: e.code == 'cooling_off');
    } on MetaMaskRefusal catch (e) {
      if (mounted) await _refused(e.message);
    } catch (e) {
      if (mounted) await _refused(e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  Future<void> _refused(String message, {bool cooling = false}) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: Keeper(size: 104, mood: cooling ? KeeperMood.sleepy : KeeperMood.alarmed),
          title: Text(cooling ? 'Cooling-off' : 'Not signed'),
          content: Text(cooling
              ? '$message\n\nScan MetaMask\'s request again after the wait. The delay protects you if '
                  'someone talks you into paying a new address in a hurry.'
              : message),
          actions: [ElevatedButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final record = context.watch<WalletSession>().record;
    if (record == null) return const Scaffold();
    String? qr;
    String? qrProblem;
    try {
      qr = MetaMaskService.accountQr(record);
    } on MetaMaskRefusal catch (e) {
      qrProblem = e.code == 'no_account_key' ? null : e.message;
    }
    return Scaffold(
      appBar: AppBar(title: const Text('MetaMask')),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 32), children: [
        const Center(child: Keeper(size: 132, mood: KeeperMood.watching)),
        const SizedBox(height: 16),
        Text('Use your CheeseKeeper with MetaMask', style: theme.textTheme.displayMedium),
        const SizedBox(height: 8),
        Text(
            'MetaMask shows your balance and talks to the blockchain; your CheeseKeeper still reads '
            'and signs every payment itself. They pass QR codes: nothing to install on the computer, '
            'and the key never leaves the device.',
            style: theme.textTheme.bodyMedium),
        const SizedBox(height: 24),
        _Step(
          number: 1,
          title: 'Connect it once',
          children: [
            if (qr != null) ...[
              Text('In MetaMask: account menu → add a hardware wallet → choose the QR-based one '
                  '("QR-based" or "Other QR wallet"), then hold this code up to the camera. Tick Account 1.',
                  style: theme.textTheme.bodyMedium),
              const SizedBox(height: 16),
              Center(
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
                  child: QrImageView(data: qr, size: 240, backgroundColor: Colors.white),
                ),
              ),
              const SizedBox(height: 14),
              Text('MetaMask must show this address for Account 1:', style: theme.textTheme.bodySmall),
              const SizedBox(height: 6),
              Center(child: AddressPill(record.address)),
            ] else if (qrProblem != null)
              MessageBanner(qrProblem)
            else if (record.hasMnemonic) ...[
              Text('This wallet was set up before MetaMask support, so it needs your recovery phrase '
                  'once to show MetaMask its account.', style: theme.textTheme.bodyMedium),
              const SizedBox(height: 12),
              OutlinedButton(onPressed: _addKey, child: const Text('Enter recovery phrase')),
            ] else
              const MessageBanner(
                  'This wallet was imported from a private key. MetaMask\'s QR connection needs a '
                  'wallet made from a recovery phrase.'),
          ],
        ),
        const SizedBox(height: 16),
        _Step(
          number: 2,
          title: 'Sign what MetaMask sends',
          children: [
            Text('Send from Account 1 in MetaMask as usual. When it shows a QR code, scan it here, check '
                'the payment, and press BOOT on the CheeseKeeper. Then let MetaMask scan the answer.',
                style: theme.textTheme.bodyMedium),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: _busy || qr == null ? null : _scan,
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Scan MetaMask request'),
            ),
            if (_status != null) ...[const SizedBox(height: 12), Text(_status!, textAlign: TextAlign.center)],
          ],
        ),
        const SizedBox(height: 16),
        _Step(
          title: 'What it will and will not sign',
          children: [
            const _Rule(ok: true, text: 'ETH and token payments, shown in full on the device'),
            const _Rule(ok: true, text: 'Payee memory, lookalike guard and cooling-off apply as usual'),
            const _Rule(ok: false, text: 'Messages and typed data (permits, "sign in" requests)'),
            const _Rule(ok: false, text: 'Approvals and other contract calls it cannot show you'),
            const SizedBox(height: 4),
            Text('Refusing what it cannot show is deliberate: blind signing is how most wallets get drained.',
                style: theme.textTheme.bodySmall),
          ],
        ),
      ]),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({this.number, required this.title, required this.children});
  final int? number;
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              if (number != null) ...[
                CircleAvatar(
                  radius: 13,
                  backgroundColor: CkColors.cheddar,
                  child: Text('$number', style: const TextStyle(color: CkColors.ink, fontWeight: FontWeight.w800)),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(child: Text(title, style: Theme.of(context).textTheme.titleMedium)),
            ]),
            const SizedBox(height: 12),
            ...children,
          ]),
        ),
      );
}

class _Rule extends StatelessWidget {
  const _Rule({required this.ok, required this.text});
  final bool ok;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(ok ? Icons.check_circle_outline : Icons.block, size: 20, color: ok ? CkColors.chive : CkColors.wax),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
        ]),
      );
}

class _ReviewSheet extends StatefulWidget {
  const _ReviewSheet({required this.summary, required this.text, this.origin});
  final TxSummary summary;
  final PaymentText text;
  final String? origin;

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
    final theme = Theme.of(context);
    final s = widget.summary;
    final t = widget.text;
    final dm = context.read<DeviceManager>();
    final screen = dm.hello?.display ?? dm.info?.display ?? false;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('MetaMask asks to sign', style: theme.textTheme.titleLarge),
          const SizedBox(height: 16),
          Center(child: Text(t.amount, style: theme.textTheme.displayLarge?.copyWith(fontSize: 30))),
          const SizedBox(height: 16),
          DetailRow('To', t.recipient, mono: true),
          if (s.token) DetailRow('Token contract', EthereumAddress.fromHex(s.to).hexEip55, mono: true),
          DetailRow('Network', '${t.network} (chain ${s.chainId})'),
          DetailRow('Network fee', 'at most ${Units.format(s.maxFee, 18, maxFraction: 8)} ETH'),
          DetailRow('Nonce', '${s.nonce}'),
          const SizedBox(height: 12),
          MessageBanner(
            screen
                ? 'Check the CheeseKeeper\'s own screen before you press BOOT: it decodes the payment '
                    'itself and must show the same amount and the full address.'
                : 'MetaMask built this payment; make sure the recipient and amount are what you meant. '
                    'After your password, press the button on the device to sign.',
            isError: !t.known,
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

/// The signature, as a QR code for MetaMask to scan.
class _SignaturePage extends StatelessWidget {
  const _SignaturePage({required this.signed, required this.text});
  final MetaMaskSigned signed;
  final PaymentText text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final net = Networks.byChainId(signed.summary.chainId.toInt());
    final url = net?.txUrl(signed.txHash);
    return Scaffold(
      appBar: AppBar(title: const Text('Signed')),
      body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 32), children: [
        const Center(child: Keeper(size: 110, mood: KeeperMood.happy)),
        const SizedBox(height: 12),
        Text('Show this to MetaMask', textAlign: TextAlign.center, style: theme.textTheme.displayMedium),
        const SizedBox(height: 8),
        Text('In MetaMask, click "Get signature" and hold this code up to the camera. MetaMask then '
            'sends the payment.', textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
        const SizedBox(height: 20),
        Center(
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
            child: QrImageView(data: signed.ur, size: 260, backgroundColor: Colors.white),
          ),
        ),
        const SizedBox(height: 20),
        DetailRow('Amount', text.amount),
        DetailRow('To', text.recipient, mono: true),
        DetailRow('Network', text.network),
        DetailRow('Transaction', signed.txHash, mono: true, sub: 'Its hash once MetaMask sends it'),
        const SizedBox(height: 8),
        if (url != null)
          OutlinedButton.icon(
            onPressed: () => openExternal(context, url),
            icon: const Icon(Icons.open_in_new),
            label: const Text('View on block explorer'),
          ),
        const SizedBox(height: 8),
        ElevatedButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
      ]),
    );
  }
}
