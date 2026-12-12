import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web3dart/web3dart.dart' show EthereumAddress;

import '../../core/chain/erc20.dart';
import '../../core/chain/payment_request.dart';
import '../../core/chain/units.dart';
import '../../core/device/ck_protocol.dart';
import '../../core/device/device_manager.dart';
import '../../core/services/chain_service.dart';
import '../../core/services/token_service.dart';
import '../../core/state/wallet_session.dart';
import '../../theme.dart';
import '../../widgets/device_widgets.dart';
import '../../widgets/fun.dart';
import '../../widgets/keeper.dart';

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

  // Checking the address on the device's own screen.
  bool _checking = false;
  String? _deviceAddress; // what the device computed from its stored key
  String? _checkError;

  /// Malware on this phone could show someone else's address here. The
  /// CheeseKeeper computes the address from the key it holds and shows it
  /// on its own screen: the user compares the two.
  Future<void> _checkOnDevice(String shown) async {
    final session = context.read<WalletSession>();
    final dm = context.read<DeviceManager>();
    final record = session.record;
    if (record == null) return;
    setState(() {
      _checking = true;
      _deviceAddress = null;
      _checkError = null;
    });
    try {
      await dm.connectSaved(record.deviceId, record.deviceIdentity, record.pairingKey);
      final a = await dm.client.showAddress();
      if (mounted) {
        setState(() => _deviceAddress = a);
        // A match is worth a little party; a mismatch gets the red warning.
        if (a.toLowerCase() == (session.address ?? '').toLowerCase()) {
          celebrate(context);
          awardHat(context, KeeperHat.detective);
        }
      }
    } on CkDeviceException catch (e) {
      if (mounted) {
        setState(() => _checkError = e.code == 'old_firmware'
            ? 'Your CheeseKeeper needs firmware 4.3 or newer to show the address.'
            : e.message);
      }
    } catch (e) {
      if (mounted) setState(() => _checkError = e.toString());
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Widget _deviceCheck(BuildContext context, String shown) {
    final theme = Theme.of(context);
    final device = _deviceAddress;
    if (device == null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        OutlinedButton.icon(
          onPressed: _checking || shown.isEmpty ? null : () => _checkOnDevice(shown),
          icon: _checking
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.screen_search_desktop_outlined, size: 18),
          label: Text(_checking ? 'Asking your CheeseKeeper…' : 'Check on your CheeseKeeper'),
        ),
        if (_checkError != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_checkError!, style: TextStyle(color: theme.colorScheme.error, fontSize: 12)),
          ),
      ]);
    }
    final same = device.toLowerCase() == shown.toLowerCase();
    final color = same ? CkColors.chive : theme.colorScheme.error;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(same ? 'Your CheeseKeeper shows this address' : 'DIFFERENT ADDRESS: DO NOT USE IT',
            style: TextStyle(color: color, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text(
          same
              ? 'Its screen now shows the address for a minute. Compare every group below with '
                  'the device itself (${deviceHasTouch(context.read<DeviceManager>()) ? 'tap DONE or press BOOT' : 'press BOOT'} '
                  'when done). Only the device screen can be trusted.'
              : 'The device computed a different address from the key it holds. This app may have '
                  'been tampered with: do not give the address above to anyone. The device says:',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 6),
        SelectableText(screenAddress(EthereumAddress.fromHex(device).hexEip55),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13, height: 1.4)),
      ]),
    );
  }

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
              const SizedBox(height: 8),
              _deviceCheck(context, address),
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
