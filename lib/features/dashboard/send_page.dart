import 'package:barcode_scan2/barcode_scan2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/models/transaction.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/transaction_service.dart';
import '../../core/services/wallet_service.dart';
import '../../core/state/wallet_session.dart';
import '../../core/utils/validators.dart';
import '../../widgets/device_widgets.dart';

/// Sending = password + CheeseKeeper (button press) -> key decrypted in
/// memory -> transaction signed on the phone -> key wiped -> broadcast.
class SendPage extends StatefulWidget {
  const SendPage({super.key});

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  final _to = TextEditingController();
  final _amount = TextEditingController();
  final _password = TextEditingController();
  String? _error;
  String? _status;
  bool _busy = false;

  @override
  void dispose() {
    _to.dispose();
    _amount.dispose();
    _password.dispose();
    super.dispose();
  }

  bool get _canScan => !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _scan() async {
    try {
      final result = await BarcodeScanner.scan();
      var text = result.rawContent.trim();
      // Accept EIP-681 style "ethereum:0xabc...@1?value=..." QR codes.
      final m = RegExp(r'0x[0-9a-fA-F]{40}').firstMatch(text);
      if (m != null) text = m.group(0)!;
      if (text.isNotEmpty) setState(() => _to.text = text);
    } catch (e) {
      setState(() => _error = 'Camera unavailable: $e');
    }
  }

  Future<void> _review() async {
    final session = context.read<WalletSession>();
    setState(() => _error = null);
    final to = _to.text.trim();
    final addrProblem = Validators.addressProblem(to);
    if (addrProblem != null) return setState(() => _error = addrProblem);
    if (to.toLowerCase() == session.address!.toLowerCase()) {
      return setState(() => _error = 'That is your own address.');
    }
    BigInt value;
    try {
      value = EthUnits.parseEther(_amount.text);
    } on FormatException catch (e) {
      return setState(() => _error = e.message);
    }
    if (value <= BigInt.zero) return setState(() => _error = 'Enter an amount above 0.');
    if (_password.text.isEmpty) return setState(() => _error = 'Enter your password to approve.');

    setState(() {
      _busy = true;
      _status = 'Checking balance and fees…';
    });
    try {
      final chain = await ChainService.status();
      final fee = await ChainService.quote();
      final balance = await ChainService.balanceWei(session.address!);
      if (balance < value + fee.maxFee) {
        throw ChainException('Not enough ETH: you have ${EthUnits.formatEther(balance)} ETH, '
            'this needs ${EthUnits.formatEther(value + fee.maxFee)} ETH including the network fee.');
      }
      if (!mounted) return;
      final confirmed = await _confirmDialog(to, value, fee, chain);
      if (confirmed != true) return;
      await _sign(to, value, fee, chain);
    } catch (e) {
      setState(() => _error = e is CkDeviceException ? e.message : e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = null;
        });
      }
    }
  }

  Future<bool?> _confirmDialog(String to, BigInt value, FeeQuote fee, ChainStatus chain) {
    Widget row(String k, String v) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 90, child: Text(k)),
            Expanded(child: SelectableText(v, style: const TextStyle(fontFamily: 'monospace'))),
          ]),
        );
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Review payment'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          row('To', to),
          row('Amount', '${EthUnits.formatEther(value, decimals: 18)} ETH'),
          row('Max fee', '${EthUnits.formatEther(fee.maxFee, decimals: 8)} ETH'),
          row('Total', '${EthUnits.formatEther(value + fee.maxFee, decimals: 8)} ETH'),
          row('Network', '${chain.networkName} (id ${chain.chainId})'),
          const SizedBox(height: 12),
          const Text('Next, press the button on your CheeseKeeper to sign.'),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Approve')),
        ],
      ),
    );
  }

  Future<void> _sign(String to, BigInt value, FeeQuote fee, ChainStatus chain) async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final vault = session.vault!;
    final messenger = ScaffoldMessenger.of(context);

    setState(() => _status = 'Connecting to your CheeseKeeper…');
    if (!dm.isConnected) await dm.connectSaved(vault.deviceId!);
    if (!mounted) return;
    setState(() => _status = 'Waiting for the device…');
    final prompt = ButtonPrompt(context, action: 'sign this payment', onCancel: () => dm.client.cancel());
    final secrets = await WalletService.unlock(
      client: dm.client,
      vault: vault,
      password: _password.text,
      onButton: prompt.show,
    ).whenComplete(prompt.close);

    String hash;
    try {
      setState(() => _status = 'Signing and broadcasting…');
      hash = await ChainService.sendEth(privateKey: secrets.privateKey, to: to, valueWei: value, fee: fee);
    } finally {
      secrets.dispose();
    }
    _password.clear();
    await TransactionService.add(WalletTransaction(
      hash: hash,
      from: vault.address,
      to: to,
      valueWei: value,
      timestamp: DateTime.now(),
      status: 'Pending',
      chainId: chain.chainId,
    ));
    _amount.clear();
    messenger.showSnackBar(SnackBar(content: Text('Sent! Transaction ${hash.substring(0, 12)}…')));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Send ETH'),
        actions: const [Padding(padding: EdgeInsets.only(right: 16), child: DeviceStatusChip())],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: _to,
          enabled: !_busy,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: 'Recipient address',
            hintText: '0x…',
            suffixIcon: _canScan
                ? IconButton(icon: const Icon(Icons.qr_code_scanner), onPressed: _busy ? null : _scan)
                : null,
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _amount,
          enabled: !_busy,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Amount (ETH)', hintText: '0.1'),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _password,
          enabled: !_busy,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Password'),
          onSubmitted: (_) => _review(),
        ),
        const SizedBox(height: 20),
        ElevatedButton.icon(
          onPressed: _busy ? null : _review,
          icon: _busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.verified_user_outlined),
          label: Text(_busy ? 'Working…' : 'Review & sign with CheeseKeeper'),
        ),
        if (_status != null) ...[const SizedBox(height: 12), Text(_status!, textAlign: TextAlign.center)],
        if (_error != null) ...[const SizedBox(height: 16), MessageBanner(_error!)],
      ]),
    );
  }
}
