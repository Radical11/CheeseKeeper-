// Pure wallet logic: amounts, payment requests, ERC-20 encoding, network
// URL policy, transaction history format.
import 'dart:convert';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/erc20.dart';
import 'package:cheese_keeper/core/chain/networks.dart';
import 'package:cheese_keeper/core/chain/payment_request.dart';
import 'package:cheese_keeper/core/chain/units.dart';
import 'package:cheese_keeper/core/models/transaction.dart';
import 'package:cheese_keeper/core/services/chain_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web3dart/crypto.dart';

void main() {
  group('Units', () {
    test('parses exactly, without floating point', () {
      expect(Units.parse('1.25', 18), BigInt.parse('1250000000000000000'));
      expect(Units.parse('.5', 6), BigInt.from(500000));
      expect(Units.parse('0.000001', 6), BigInt.one);
      expect(Units.parse('1,000', 6), BigInt.from(1000000000));
      expect(Units.parse('7', 0), BigInt.from(7));
      expect(Units.parse('0.1', 18) + Units.parse('0.2', 18), Units.parse('0.3', 18));
    });

    test('rejects malformed amounts and too many decimals', () {
      for (final bad in ['', 'abc', '1.2.3', '-1', '1e18', '0.0000001']) {
        expect(() => Units.parse(bad, 6), throwsFormatException, reason: bad);
      }
      expect(() => Units.parse('1.5', 0), throwsFormatException);
    });

    test('formats with grouping and truncation', () {
      expect(Units.format(Units.parse('1234567.891234567', 18), 18), '1,234,567.891234');
      expect(Units.format(BigInt.zero, 18), '0');
      expect(Units.format(BigInt.one, 18), '<0.000001');
      expect(Units.format(Units.parse('2.5', 6), 6), '2.5');
      expect(Units.plain(Units.parse('0.000000000000000001', 18), 18), '0.000000000000000001');
      expect(Units.plain(Units.parse('42', 6), 6), '42');
      expect(Units.formatGwei(BigInt.from(1500000000)), '1.5');
    });
  });

  group('EIP-681 payment requests', () {
    const addr = '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1';
    const token = '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238';

    test('a bare address', () {
      final r = PaymentRequest.parse('  $addr ');
      expect(r.to, addr);
      expect(r.chainId, isNull);
      expect(r.amount, isNull);
    });

    test('ETH with chain and scientific-notation value', () {
      final r = PaymentRequest.parse('ethereum:$addr@11155111?value=2.014e18');
      expect(r.to, addr);
      expect(r.chainId, 11155111);
      expect(r.amount, BigInt.parse('2014000000000000000'));
      expect(r.isTokenRequest, isFalse);
    });

    test('token transfer request', () {
      final r = PaymentRequest.parse('ethereum:$token@11155111/transfer?address=$addr&uint256=1000000');
      expect(r.token, token);
      expect(r.to, addr);
      expect(r.amount, BigInt.from(1000000));
    });

    test('round trip with build()', () {
      const t = TokenInfo(address: token, symbol: 'USDC', decimals: 6);
      for (final uri in [
        PaymentRequest.build(to: addr, chainId: 1, amount: BigInt.from(5)),
        PaymentRequest.build(to: addr, chainId: 1),
        PaymentRequest.build(to: addr, chainId: 11155111, token: t, amount: BigInt.from(7)),
      ]) {
        final r = PaymentRequest.parse(uri);
        expect(r.to, addr);
        expect(PaymentRequest.build(to: r.to, chainId: r.chainId!, token: r.token == null ? null : t, amount: r.amount),
            uri);
      }
    });

    test('rejects junk', () {
      for (final bad in [
        'bitcoin:1abc',
        'ethereum:0x123',
        'ethereum:$addr@abc',
        'ethereum:$addr?value=1.5',
        'ethereum:$token/approve?address=$addr',
        'ethereum:$token/transfer?uint256=1',
      ]) {
        expect(() => PaymentRequest.parse(bad), throwsFormatException, reason: bad);
      }
    });
  });

  group('ERC-20 encoding', () {
    test('selectors are the keccak of the signatures', () {
      String sel(String s) => bytesToHex(keccak256(Uint8List.fromList(utf8.encode(s))).sublist(0, 4));
      expect(Erc20.transferSelector, sel('transfer(address,uint256)'));
      expect(Erc20.balanceOfSelector, sel('balanceOf(address)'));
      expect(Erc20.symbolSelector, sel('symbol()'));
      expect(Erc20.nameSelector, sel('name()'));
      expect(Erc20.decimalsSelector, sel('decimals()'));
    });

    test('transfer data round trip', () {
      const to = '0x90f8bf6a479f320ead074411a4b0e7944ea8c9c1';
      final data = Erc20.transferData(to, BigInt.from(123450000));
      expect(data.length, 68);
      final d = Erc20.decodeTransfer(data)!;
      expect(d.to, to);
      expect(d.amount, BigInt.from(123450000));
      expect(Erc20.decodeTransfer(Uint8List(68)), isNull);
    });

    test('decodes ABI strings and bytes32 symbols', () {
      // "USDC" as an ABI-encoded string
      const abi = '0x'
          '0000000000000000000000000000000000000000000000000000000000000020'
          '0000000000000000000000000000000000000000000000000000000000000004'
          '5553444300000000000000000000000000000000000000000000000000000000';
      expect(Erc20.decodeString(abi), 'USDC');
      // "MKR" as bytes32 (how MakerDAO's token answers)
      expect(Erc20.decodeString('0x4d4b520000000000000000000000000000000000000000000000000000000000'), 'MKR');
      expect(() => Erc20.decodeString('0x'), throwsFormatException);
      expect(Erc20.cleanSymbol(' US${String.fromCharCode(0x202E)}DC\n'), 'USDC');
    });

    test('built-in token addresses are valid checksummed addresses', () {
      for (final list in Erc20.builtIn.values) {
        for (final t in list) {
          expect(RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(t.address), isTrue, reason: t.symbol);
        }
      }
    });
  });

  group('networks', () {
    test('plain http only on this machine or the local network', () {
      expect(Networks.rpcUrlProblem('http://127.0.0.1:8545'), isNull);
      expect(Networks.rpcUrlProblem('http://10.0.2.2:8545'), isNull);
      expect(Networks.rpcUrlProblem('http://192.168.1.50:8545'), isNull);
      expect(Networks.rpcUrlProblem('http://172.20.0.3:8545'), isNull);
      expect(Networks.rpcUrlProblem('http://localhost:8545'), isNull);
      expect(Networks.rpcUrlProblem('https://ethereum-sepolia-rpc.publicnode.com'), isNull);
      expect(Networks.rpcUrlProblem('http://rpc.example.org'), isNotNull);
      expect(Networks.rpcUrlProblem('http://8.8.8.8:8545'), isNotNull);
      expect(Networks.rpcUrlProblem('http://172.32.0.1'), isNotNull);
      expect(Networks.rpcUrlProblem('ftp://x'), isNotNull);
      expect(Networks.rpcUrlProblem('nonsense'), isNotNull);
    });

    test('presets', () {
      expect(Networks.sepolia.chainId, 11155111);
      expect(Networks.mainnet.realFunds, isTrue);
      expect(Networks.sepolia.realFunds, isFalse);
      expect(Networks.local('http://127.0.0.1:8545').isLocal, isTrue);
      expect(Networks.custom('https://x', 1).explorer, Networks.mainnet.explorer);
      expect(Networks.sepolia.txUrl('0xab'), 'https://sepolia.etherscan.io/tx/0xab');
    });
  });

  group('prepared transactions', () {
    final fee = FeeOption.eip1559(FeeSpeed.normal, BigInt.from(30), BigInt.from(2), BigInt.from(14));

    test('ETH: value to the recipient, no data', () {
      final tx = PreparedTx(
        network: Networks.sepolia,
        from: '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1',
        to: '0xFFcf8FDEE72ac11b5c542428B35EEF5769C409f0',
        amount: BigInt.from(1000),
        gasLimit: 21000,
        fee: fee,
        nonce: 3,
      );
      final t = tx.transaction();
      expect(t.isEIP1559, isTrue);
      expect(t.value!.getInWei, BigInt.from(1000));
      expect(t.data, isEmpty);
      expect(tx.maxFeeWei, BigInt.from(30 * 21000));
      expect(tx.expectedFeeWei, BigInt.from(16 * 21000));
      expect(tx.unsigned().hash.length, 32);
    });

    test('token: zero value to the contract, transfer data to the recipient', () {
      const token = TokenInfo(address: '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238', symbol: 'USDC', decimals: 6);
      final tx = PreparedTx(
        network: Networks.sepolia,
        from: '0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1',
        to: '0xFFcf8FDEE72ac11b5c542428B35EEF5769C409f0',
        token: token,
        amount: BigInt.from(5000000),
        gasLimit: 60000,
        fee: FeeOption.legacy(FeeSpeed.slow, BigInt.from(10)),
        nonce: 0,
      );
      final t = tx.transaction();
      expect(t.isEIP1559, isFalse);
      expect(t.to!.hexEip55, token.address);
      expect(t.value!.getInWei, BigInt.zero);
      final d = Erc20.decodeTransfer(t.data!)!;
      expect(d.to, tx.to.toLowerCase());
      expect(d.amount, BigInt.from(5000000));
      expect(tx.symbol, 'USDC');
    });
  });

  test('history entries survive a round trip and read 1.x entries', () {
    final tx = WalletTransaction(
      hash: '0xabc',
      from: '0x1',
      to: '0x2',
      amount: BigInt.parse('123456789012345678901'),
      timestamp: DateTime.utc(2026, 1, 2, 3, 4),
      status: 'Pending',
      chainId: 11155111,
      symbol: 'USDC',
      decimals: 6,
      token: '0x1c7D',
      nonce: 9,
      feeWei: BigInt.from(42),
    );
    final back = WalletTransaction.fromMap(jsonDecode(jsonEncode(tx.toMap())) as Map<String, dynamic>);
    expect(back.toMap(), tx.toMap());
    final old = WalletTransaction.fromMap({
      'hash': '0x1',
      'from': '0x1',
      'to': '0x2',
      'valueWei': '5',
      'timestamp': '2025-01-01T00:00:00.000',
      'status': 'Success',
      'chainId': 1337,
    });
    expect(old.amount, BigInt.from(5));
    expect(old.symbol, 'ETH');
  });
}
