import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/state/wallet_session.dart';

class ReceivePage extends StatelessWidget {
  const ReceivePage({super.key});

  @override
  Widget build(BuildContext context) {
    final address = context.watch<WalletSession>().address ?? '';
    return Scaffold(
      appBar: AppBar(title: const Text('Receive')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(children: [
            const Text('Send only ETH on the network configured in Settings to this address.',
                textAlign: TextAlign.center),
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
              child: QrImageView(data: address, size: 220, backgroundColor: Colors.white),
            ),
            const SizedBox(height: 24),
            SelectableText(address,
                textAlign: TextAlign.center, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: address));
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('Address copied')));
              },
              icon: const Icon(Icons.copy),
              label: const Text('Copy address'),
            ),
          ]),
        ),
      ),
    );
  }
}
