// The QR layer between MetaMask and the CheeseKeeper app (ERC-4527 / UR):
// CBOR, bytewords, animated fountain-coded QR codes and the eth-sign-request
// / eth-signature payloads. The vectors in test/fixtures/ur_vectors.json come
// from the reference libraries MetaMask's stack uses (see
// tool/metamask_compat/vectors.mjs); end-to-end checks against MetaMask's own
// keyring are in metamask_compat_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/tx_policy.dart';
import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/qr/cbor.dart';
import 'package:cheese_keeper/core/qr/eth_qr.dart';
import 'package:cheese_keeper/core/qr/ur.dart';
import 'package:cheese_keeper/core/services/metamask_service.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';

const _mnemonic = 'test test test test test test test test test test test junk';

Uint8List _hex(String h) => fromHex(h);

Map<String, dynamic> get _vectors =>
    jsonDecode(File('test/fixtures/ur_vectors.json').readAsStringSync()) as Map<String, dynamic>;

UR _decodeAll(Iterable<String> parts) {
  final d = URDecoder();
  for (final p in parts) {
    d.receive(p);
    if (d.isComplete) return d.result!;
  }
  throw StateError('incomplete after ${parts.length} parts');
}

WalletRecord _record({AccountKey? account}) {
  final pk = HdWallet.privateKeyFromMnemonic(_mnemonic);
  return WalletRecord(
    address: HdWallet.addressOf(pk),
    publicKey: ethPublicKey(pk),
    salt: Uint8List(16),
    iterations: 1000,
    deviceId: 'test',
    deviceIdentity: Uint8List(65),
    pairingKey: p256Generate(),
    account: account ?? HdWallet.accountKeyFromMnemonic(_mnemonic),
  );
}

void main() {
  group('CBOR', () {
    test('round trips the values the payloads use', () {
      final values = <Object?>[
        0, 23, 24, 255, 256, 65535, 65536, 0xFFFFFFFF, 0x100000000, -1, -24, -25, -1000,
        true, false, null, '', 'CheeseKeeper', Uint8List(0), _hex('00ff10'),
        [1, 'a', Uint8List(3), <Object?>[]],
        {1: CborTag(37, Uint8List(16)), 2: 'x', 3: [44, true, 60, true]},
      ];
      for (final v in values) {
        final back = cborDecode(cborEncode(v));
        expect(cborEncode(back), cborEncode(v), reason: '$v');
      }
    });

    test('known encodings (RFC 8949 appendix A)', () {
      expect(toHex(cborEncode(1000000)), '1a000f4240');
      expect(toHex(cborEncode(-100)), '3863');
      expect(toHex(cborEncode([1, [2, 3], [4, 5]])), '8301820203820405');
      expect(toHex(cborEncode({1: 2, 3: 4})), 'a201020304');
      expect(toHex(cborEncode('IETF')), '6449455446');
    });

    test('rejects truncated, oversized and unsupported input', () {
      for (final bad in ['', '5a', '5affffffff00', '82', 'a1', 'a20101 0102'.replaceAll(' ', ''), 'f93c00', '1f', 'ff']) {
        expect(() => cborDecode(_hex(bad)), throwsA(isA<CborException>()), reason: bad);
      }
      // Nesting bomb.
      expect(() => cborDecode(Uint8List.fromList(List.filled(100, 0x81) + [0])), throwsA(isA<CborException>()));
    });
  });

  group('bytewords', () {
    test('round trip and checksum', () {
      final data = _hex('d9012ca20150c7098580125e2ab0981253468b2dbc5202d8641947da');
      final text = bytewordsEncode(data);
      expect(bytewordsDecode(text), data);
      expect(bytewordsDecode(text.toUpperCase()), data);
      final broken = '${text.substring(0, 10)}${text[10] == 'a' ? 'b' : 'a'}${text.substring(11)}';
      expect(() => bytewordsDecode(broken), throwsA(isA<UrException>()));
    });
  });

  group('animated QR codes (reference vectors)', () {
    for (final v in (_vectors['multipart'] as List).cast<Map<String, dynamic>>()) {
      final parts = (v['parts'] as List).cast<String>();
      final count = v['count'] as int;
      final want = _hex(v['cbor'] as String);
      final name = '${v['size']} bytes in ${v['fragment']}-byte fragments ($count)';

      test('$name: in order', () {
        final ur = _decodeAll(parts);
        expect(ur.type, v['type']);
        expect(ur.cbor, want);
      });

      test('$name: half the plain frames missed (fountain frames fill in)', () {
        final ur = _decodeAll([for (var i = 0; i < parts.length; i++) if (i >= count || i.isOdd) parts[i]]);
        expect(ur.cbor, want);
      });

      test('$name: only fountain frames, upper case, out of order', () {
        final mixed = parts.sublist(count).map((p) => p.toUpperCase()).toList().reversed;
        expect(_decodeAll(mixed).cbor, want);
      });
    }

    test('frames from two codes are not mixed', () {
      final a = ((_vectors['multipart'] as List)[1] as Map)['parts'] as List;
      final b = ((_vectors['multipart'] as List)[3] as Map)['parts'] as List;
      final d = URDecoder()..receive(a[0] as String);
      expect(() => d.receive(b[0] as String), throwsA(isA<UrException>()));
    });

    test('oversized announcements are refused', () {
      final part = cborEncode([1, 5000, 1000000, 1, Uint8List(200)]);
      expect(() => URDecoder().receive('ur:bytes/1-5000/${bytewordsEncode(part)}'), throwsA(isA<UrException>()));
    });
  });

  group('MetaMask payloads', () {
    final sr = _vectors['signRequest'] as Map<String, dynamic>;

    void checkRequest(EthSignRequest r) {
      expect(r.requestIdText, sr['requestId']);
      expect(toHex(r.signData), sr['signData']);
      expect(r.dataType.code, sr['dataType']);
      expect(r.chainId, sr['chainId']);
      expect(r.path, sr['path']);
      expect(r.sourceFingerprint, sr['xfp']);
    }

    test('reads a reference eth-sign-request, single and animated', () {
      checkRequest(EthSignRequest.fromUR(_decodeAll([sr['single'] as String])));
      final parts = (sr['parts'] as List).cast<String>();
      checkRequest(EthSignRequest.fromUR(_decodeAll(parts.skip(1))));
    });

    test('the account key leads to the wallet key, and the QR code carries it', () {
      final account = HdWallet.accountKeyFromMnemonic(_mnemonic);
      final pk = HdWallet.privateKeyFromMnemonic(_mnemonic);
      expect(HdWallet.publicKeyFromAccount(account), HdWallet.compress(ethPublicKey(pk)));
      // Well-known: account 0 of this phrase (Hardhat / Anvil default).
      expect(HdWallet.addressOf(pk), '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266');
      final ur = _decodeAll([urEncode(accountUr(account))]);
      expect(ur.type, 'crypto-hdkey');
      final m = cborDecode(ur.cbor) as Map;
      expect(m[3], account.publicKey);
      expect(m[4], account.chainCode);
      expect((m[6] as CborTag).tag, 304);
      expect(((m[6] as CborTag).value as Map)[2], account.masterFingerprint);
      expect(m[10], 'account.standard');
      final back = AccountKey.fromJson(jsonDecode(jsonEncode(account.toJson())) as Map<String, dynamic>);
      expect(back.publicKey, account.publicKey);
      expect(back.masterFingerprint, account.masterFingerprint);
    });

    test('eth-signature layout', () {
      final id = Uint8List.fromList(List.generate(16, (i) => i));
      final sig = Uint8List.fromList(List.generate(65, (i) => i));
      final m = cborDecode(_decodeAll([urEncode(ethSignatureUr(id, sig))]).cbor) as Map;
      expect(m[1], CborTag(37, id));
      expect(m[2], sig);
    });
  });

  group('requests the phone refuses before the device sees them', () {
    final record = _record();
    final account = record.account!;
    final payload = _hex(
        '02f283aa36a7038459682f008506fc23ac00825208945aaeb6053f3e94c9b9a09f33669435e7ef1beaed872386f26fc1000080c0');

    EthSignRequest req({
      Uint8List? data,
      EthDataType type = EthDataType.typedTransaction,
      int? chainId = 11155111,
      String? path = AccountKey.walletPath,
      int? xfp,
    }) =>
        EthSignRequest(
          requestId: Uint8List(16),
          signData: data ?? payload,
          dataType: type,
          chainId: chainId,
          path: path,
          sourceFingerprint: xfp ?? account.masterFingerprint,
        );

    Matcher refused(String code) => throwsA(isA<MetaMaskRefusal>().having((e) => e.code, 'code', code));

    test('a plain payment passes', () {
      final s = MetaMaskService.check(record, req());
      expect(s.chainId, BigInt.from(11155111));
      expect(s.amount, BigInt.from(10).pow(16));
    });

    test('messages and typed data (permits) are refused', () {
      expect(() => MetaMaskService.check(record, req(type: EthDataType.personalMessage, data: utf8.encode('hi'))),
          refused('unsupported_message'));
      expect(() => MetaMaskService.check(record, req(type: EthDataType.typedData, data: Uint8List.fromList(utf8.encode('{}')))),
          refused('unsupported_message'));
    });

    test('another account, another wallet, another chain', () {
      expect(() => MetaMaskService.check(record, req(path: "m/44'/60'/0'/0/1")), refused('wrong_account'));
      expect(() => MetaMaskService.check(record, req(xfp: account.masterFingerprint ^ 1)), refused('wrong_wallet'));
      expect(() => MetaMaskService.check(record, req(chainId: 1)), refused('bad_tx'));
      expect(() => MetaMaskService.check(record, req(type: EthDataType.transaction)), refused('bad_tx'));
    });

    test('contract calls such as approve() are refused', () {
      // approve(spender, max) to USDC on Sepolia.
      final approve = parseFriendlyApprove();
      expect(() => MetaMaskService.check(record, req(data: approve)), refused('unsupported_tx'));
    });
  });

  test('fuzz: damaged QR codes never crash the decoder', () {
    final rnd = Random(4527);
    final sources = [
      (_vectors['signRequest'] as Map)['single'] as String,
      ...((_vectors['multipart'] as List)[2] as Map)['parts'] as List,
    ].cast<String>();
    for (var i = 0; i < 3000; i++) {
      final s = sources[rnd.nextInt(sources.length)].split('');
      for (var k = rnd.nextInt(4) + 1; k > 0; k--) {
        final at = rnd.nextInt(s.length);
        switch (rnd.nextInt(3)) {
          case 0:
            s[at] = String.fromCharCode(97 + rnd.nextInt(26));
          case 1:
            s.removeAt(at);
          default:
            s.insert(at, String.fromCharCode(97 + rnd.nextInt(26)));
        }
      }
      try {
        final d = URDecoder()..receive(s.join());
        if (d.isComplete) EthSignRequest.fromUR(d.result!);
      } on UrException {
        // expected
      } on CborException {
        // expected
      }
    }
    // Also random CBOR wrapped in valid bytewords.
    for (var i = 0; i < 2000; i++) {
      final body = Uint8List.fromList(List.generate(rnd.nextInt(80) + 1, (_) => rnd.nextInt(256)));
      try {
        EthSignRequest.fromUR(UR('eth-sign-request', body));
      } on UrException {
        // expected
      }
    }
  });
}

/// approve(0x5aAe..., 2^256-1) on USDC Sepolia, EIP-1559, chain 11155111.
Uint8List parseFriendlyApprove() {
  // Built by hand: 0x02 || rlp([chainId, nonce, prio, max, gas, to, 0, data, []]).
  final data = '095ea7b3${'0' * 24}5aaeb6053f3e94c9b9a09f33669435e7ef1beaed${'f' * 64}';
  final fields = <List<int>>[
    _rlpInt(11155111),
    _rlpInt(6),
    _rlpInt(1500000000),
    _rlpInt(30000000000),
    _rlpInt(65000),
    [0x94, ...fromHex('1c7d4b196cb0c7b01d743fbc6116a902379c7238')],
    [0x80],
    [0xb8, 68, ...fromHex(data)],
    [0xc0],
  ];
  final body = [for (final f in fields) ...f];
  final list = body.length <= 55 ? [0xc0 + body.length, ...body] : [0xf8, body.length, ...body];
  final tx = Uint8List.fromList([0x02, ...list]);
  expect(() => parseUnsignedTx(tx), throwsA(isA<TxRejected>()));
  return tx;
}

List<int> _rlpInt(int v) {
  final b = <int>[];
  for (var x = v; x > 0; x >>= 8) {
    b.insert(0, x & 0xFF);
  }
  if (b.length == 1 && b[0] < 0x80) return b;
  return [0x80 + b.length, ...b];
}
