import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/qr/ur.dart';
import '../../theme.dart';

/// Scans a UR QR code, single or animated (MetaMask cycles through frames
/// for larger requests: keep the camera on it until the bar fills).
/// Pops with the assembled [UR].
class UrScanPage extends StatefulWidget {
  const UrScanPage({super.key, this.title = 'Scan MetaMask request'});
  final String title;

  @override
  State<UrScanPage> createState() => _UrScanPageState();
}

class _UrScanPageState extends State<UrScanPage> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  URDecoder _decoder = URDecoder();
  String? _hint;
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final code in capture.barcodes) {
      final text = code.rawValue;
      if (text == null) continue;
      try {
        _decoder.receive(text);
        _hint = null;
      } on UrException catch (e) {
        // A frame from another code (e.g. MetaMask switched requests):
        // start over rather than mixing them.
        if (e.message.contains('mixed')) _decoder = URDecoder();
        _hint = e.message;
      }
      if (_decoder.isComplete) {
        _done = true;
        _controller.stop();
        Navigator.of(context).pop(_decoder.result);
        return;
      }
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final parts = _decoder.expectedParts;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(children: [
        Expanded(
          child: Stack(fit: StackFit.expand, children: [
            MobileScanner(
              controller: _controller,
              onDetect: _onDetect,
              errorBuilder: (context, error) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    error.errorCode == MobileScannerErrorCode.permissionDenied
                        ? 'Camera access is off. Allow it for CheeseKeeper in your phone\'s settings to scan MetaMask\'s code.'
                        : 'The camera could not start (${error.errorCode.name}).',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
            IgnorePointer(
              child: Center(
                child: Container(
                  width: 260,
                  height: 260,
                  decoration: BoxDecoration(
                    border: Border.all(color: CkColors.cheddar, width: 3),
                    borderRadius: BorderRadius.circular(24),
                  ),
                ),
              ),
            ),
          ]),
        ),
        Container(
          color: CkColors.rind,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(
              parts == null
                  ? 'Point the camera at the QR code MetaMask shows.'
                  : 'Hold steady: MetaMask\'s code is animated. ${_decoder.receivedParts} of $parts parts.',
              style: theme.textTheme.bodyLarge,
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: parts == null ? 0 : _decoder.progress, minHeight: 6),
            ),
            if (_hint != null) ...[
              const SizedBox(height: 10),
              Text(_hint!, style: const TextStyle(color: CkColors.wax)),
            ],
          ]),
        ),
      ]),
    );
  }
}
