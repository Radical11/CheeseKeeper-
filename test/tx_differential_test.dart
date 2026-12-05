// Differential test of the two transaction decoders: the firmware's
// (ck_eth.cpp, via the fuzzer in firmware/host/fuzz.cpp) and the app's
// (lib/core/chain/tx_policy.dart). The fuzzer mutates and generates unsigned
// transactions and writes what the device decided; the app must decide the
// same for every one (accept or refuse, the same refusal code, the same
// reading). Skipped until the fuzzer is built:
//   powershell -ExecutionPolicy Bypass -File firmware\host\fuzz.ps1 -BuildOnly
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/tx_policy.dart';
import 'package:flutter_test/flutter_test.dart';

String get fuzzPath => [
      Directory.current.path,
      'firmware',
      'host',
      'build',
      'fuzz',
      Platform.isWindows ? 'fuzz.exe' : 'fuzz',
    ].join(Platform.pathSeparator);

Uint8List _hex(String h) {
  final out = Uint8List(h.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(h.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}

void main() {
  final available = File(fuzzPath).existsSync();

  test('the app decodes every fuzzed transaction exactly like the firmware', () async {
    final dir = await Directory.systemTemp.createTemp('ck_txdiff');
    final corpus = '${dir.path}${Platform.pathSeparator}corpus.txt';
    try {
      final r = await Process.run(fuzzPath, ['rlp', '20261205', '30000', corpus]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      var n = 0, accepted = 0;
      final problems = <String>[];
      for (final line in File(corpus).readAsLinesSync()) {
        final parts = line.split('\t');
        if (parts.length < 2) continue;
        n++;
        final fw = parts[1];
        String app;
        TxSummary? summary;
        try {
          summary = parseUnsignedTx(_hex(parts[0]));
          app = 'ok';
        } on TxRejected catch (e) {
          app = e.code;
        } catch (e) {
          app = 'exception ${e.runtimeType}';
        }
        if (fw != app) {
          problems.add('firmware $fw, app $app: ${parts[0]}');
        } else if (fw == 'ok') {
          accepted++;
          final device = TxSummary.fromJson(jsonDecode(parts[2]) as Map<String, dynamic>);
          if (device != summary) problems.add('reading differs: ${parts[2]} vs $summary');
        }
        if (problems.length >= 5) break;
      }
      expect(problems, isEmpty);
      expect(n, greaterThan(29000));
      expect(accepted, greaterThan(5000), reason: 'the corpus must reach the accepting paths');
    } finally {
      await dir.delete(recursive: true);
    }
  }, skip: available ? false : 'fuzzer not built (firmware/host/fuzz.ps1 -BuildOnly)');
}
