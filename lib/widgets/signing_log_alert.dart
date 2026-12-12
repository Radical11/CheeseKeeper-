import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/services/signing_log.dart';
import '../core/state/wallet_session.dart';

/// Red banner when the device's signing log does not match this phone's
/// copy (signatures this phone did not ask for, or a reset/replaced device).
class SigningLogAlert extends StatelessWidget {
  const SigningLogAlert({super.key});

  Future<void> _accept(BuildContext context, SigningLogCheck alert) async {
    final address = context.read<WalletSession>().address;
    final device = alert.device;
    if (address == null || device == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Accept the device\'s log?'),
        content: const Text('Only if you know why it moved: for example you restored this '
            'app from a backup, or used the device through another installation. Otherwise '
            'treat the wallet as compromised and move your funds to a new one.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Accept')),
        ],
      ),
    );
    if (ok == true) await SigningLog.accept(address, device);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<SigningLogCheck?>(
        valueListenable: SigningLog.alert,
        builder: (context, alert, _) {
          if (alert == null || alert.ok) return const SizedBox.shrink();
          final c = Theme.of(context).colorScheme.error;
          return Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 16),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.withValues(alpha: 0.12),
              border: Border.all(color: c),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.report_outlined, color: c),
                const SizedBox(width: 8),
                Text('SIGNING LOG ALERT', style: TextStyle(color: c, fontWeight: FontWeight.w700)),
              ]),
              const SizedBox(height: 8),
              Text(alert.message),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                    onPressed: () => _accept(context, alert), child: const Text('I know why')),
              ),
            ]),
          );
        },
      );
}
