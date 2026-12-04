import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/chain/erc20.dart';
import '../../core/chain/payment_request.dart';
import '../../core/chain/units.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/token_service.dart';
import '../../core/state/wallet_session.dart';
import '../../widgets/device_widgets.dart';

/// Shows the address as a QR code. With an amount it becomes an EIP-681
/// payment request that wallets (including this one) fill in automatically.
class ReceivePage extends StatefulWidget {
  const ReceivePage({super.key});

  @override
  State<ReceivePage> createState() => _ReceivePageState();
}

class _ReceivePageState extends State<ReceivePage> {
  final _amount = TextEditingController();
  List<TokenInfo> _tokens = [];
  String _asset = 'native';

  @override
  void initState() {
    super.initState();
    _loadTokens();
  }

  Future<void> _loadTokens() async {
    final t = await TokenService.tokens(ChainService.network.chainId);
    if (!mounted) return;
    setState(() {
      _tokens = t;
      if (!_tokens.any((x) => x.address.toLowerCase() == _asset)) _asset = 'native';
    });
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  TokenInfo? get _token {
    for (final t in _tokens) {
      if (t.address.toLowerCase() == _asset) return t;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final address = context.watch<WalletSession>().address ?? '';
    final net = ChainService.network;
    final token = _token;
    BigInt? amount;
    String? amountError;
    if (_amount.text.trim().isNotEmpty) {
      try {
        amount = Units.parse(_amount.text, token?.decimals ?? 18);
      } on FormatException catch (e) {
        amountError = e.message;
      }
    }
    final requesting = amount != null || token != null;
    final qrData = requesting
        ? PaymentRequest.build(to: address, chainId: net.chainId, token: token, amount: amount)
        : address;
    final symbol = token?.symbol ?? net.symbol;
    return Scaffold(
      appBar: AppBar(title: const Text('Receive')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Center(child: NetworkChip(net)),
              const SizedBox(height: 12),
              Text('Only send $symbol on ${net.name} to this address. Funds sent on another network '
                  'may be lost.',
                  textAlign: TextAlign.center),
              const SizedBox(height: 20),
              Center(
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
                  child: QrImageView(data: qrData, size: 220, backgroundColor: Colors.white),
                ),
              ),
              const SizedBox(height: 18),
              SelectableText(address,
                  textAlign: TextAlign.center, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => copyText(context, address),
                    icon: const Icon(Icons.copy, size: 18),
                    label: const Text('Copy address'),
                  ),
                ),
                if (requesting) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => copyText(context, qrData, what: 'Payment link'),
                      icon: const Icon(Icons.link, size: 18),
                      label: const Text('Copy request'),
                    ),
                  ),
                ],
              ]),
              const SizedBox(height: 24),
              Text('Request a specific amount (optional)', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _amount,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: 'Amount', errorText: amountError),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('rx-$_asset-${_tokens.length}'),
                    initialValue: _asset,
                    decoration: const InputDecoration(labelText: 'Asset'),
                    items: [
                      DropdownMenuItem(value: 'native', child: Text(net.symbol)),
                      for (final t in _tokens) DropdownMenuItem(value: t.address.toLowerCase(), child: Text(t.symbol)),
                    ],
                    onChanged: (v) => setState(() => _asset = v ?? 'native'),
                  ),
                ),
              ]),
              if (requesting)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'The QR code is now a payment request for '
                    '${amount == null ? 'any amount of' : Units.format(amount, token?.decimals ?? 18, maxFraction: 18)} '
                    '$symbol on ${net.name}.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
