// End-to-end payments on a real local blockchain, signed by the device:
//   pair (key moves into the device) -> faucet -> EIP-1559 ETH payment ->
//   ERC-20 deploy + token payment -> history -> chain-id guard.
//
// The device is the firmware core compiled for the PC (ck_sim) when built,
// otherwise the in-app simulator. Needs a local dev node; skipped when none
// is reachable:
//   cd local-chain; npm install; npm run chain
// Override the node with CK_RPC_URL=http://host:8545.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cheese_keeper/core/chain/networks.dart';
import 'package:cheese_keeper/core/chain/units.dart';
import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/services/chain_service.dart';
import 'package:cheese_keeper/core/services/payment_service.dart';
import 'package:cheese_keeper/core/services/portfolio.dart';
import 'package:cheese_keeper/core/services/token_service.dart';
import 'package:cheese_keeper/core/services/transaction_service.dart';
import 'package:cheese_keeper/core/services/wallet_service.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web3dart/crypto.dart';

import 'support/device_harness.dart';

Future<int?> _localChainId(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req = await client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'eth_chainId', 'params': []}));
    final resp = await req.close().timeout(const Duration(seconds: 3));
    final body = jsonDecode(await resp.transform(utf8.decoder).join()) as Map<String, dynamic>;
    final id = int.parse((body['result'] as String).substring(2), radix: 16);
    return Networks.isLocalChainId(id) ? id : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<bool> _waitMined(String hash) async {
  for (var i = 0; i < 80; i++) {
    final s = await ChainService.receiptStatus(hash);
    if (s != null) return s;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  throw StateError('transaction $hash not mined');
}

String _word(BigInt v) => v.toRadixString(16).padLeft(64, '0');

/// ABI encoding of a dynamic string argument's tail (length + padded data).
String _stringTail(String s) {
  final bytes = utf8.encode(s);
  final hex = bytesToHex(bytes);
  final padded = hex.padRight(((hex.length + 63) ~/ 64) * 64, '0');
  return _word(BigInt.from(bytes.length)) + padded;
}

String _selector(String signature) => bytesToHex(keccak256(Uint8List.fromList(utf8.encode(signature))).sublist(0, 4));

/// Deploys local-chain/contracts/TestToken.json from the node's faucet
/// account and returns its address.
Future<String> _deployToken(String name, String symbol, int decimals) async {
  final art = jsonDecode(File('local-chain/contracts/TestToken.json').readAsStringSync()) as Map<String, dynamic>;
  final nameTail = _stringTail(name);
  final args = _word(BigInt.from(0x60)) +
      _word(BigInt.from(0x60 + nameTail.length ~/ 2)) +
      _word(BigInt.from(decimals)) +
      nameTail +
      _stringTail(symbol);
  final accounts = await ChainService.rpc('eth_accounts', []) as List<dynamic>;
  final hash = await ChainService.rpc('eth_sendTransaction', [
    {'from': accounts.first, 'data': '${art['bytecode']}$args', 'gas': '0x2dc6c0'}
  ]) as String;
  expect(await _waitMined(hash), isTrue);
  final receipt = await ChainService.rpc('eth_getTransactionReceipt', [hash]) as Map<String, dynamic>;
  return receipt['contractAddress'] as String;
}

Future<void> _mint(String token, String to, BigInt amount) async {
  final accounts = await ChainService.rpc('eth_accounts', []) as List<dynamic>;
  final data = '0x${_selector('mint(address,uint256)')}${to.substring(2).toLowerCase().padLeft(64, '0')}${_word(amount)}';
  final hash = await ChainService.rpc('eth_sendTransaction', [
    {'from': accounts.first, 'to': token, 'data': data}
  ]) as String;
  expect(await _waitMined(hash), isTrue);
}

void main() async {
  final rpc = Platform.environment['CK_RPC_URL'] ?? 'http://127.0.0.1:8545';
  final chainId = await _localChainId(rpc);

  test('pay ETH and tokens from a CheeseKeeper wallet on a local chain', () async {
    SharedPreferences.setMockInitialValues({});
    final status = await ChainService.selectNetwork(Networks.local(rpc));
    expect(status.chainId, chainId);
    final DeviceHarness device = firmwareSimAvailable
        ? await FirmwareSimHarness.start(const DeviceOptions(autoButton: true))
        : await DartSimHarness.start(const DeviceOptions(autoButton: true));
    addTearDown(device.close);

    // 1. Setup: a fresh wallet whose key moves into the device.
    const password = 'correct horse 42';
    final mnemonic = HdWallet.generateMnemonic();
    final record = await WalletService.createWallet(
      client: device.client,
      password: password,
      privateKey: HdWallet.privateKeyFromMnemonic(mnemonic),
      hasMnemonic: true,
      deviceId: 'test-device',
      iterations: 1000,
    );
    expect((await WalletService.loadRecord())!.address, record.address);
    expect(WalletService.phraseMatches(record, mnemonic), isTrue);
    final from = record.address;

    // 2. Fund it from the dev node's faucet account.
    expect(await ChainService.balanceWei(from), BigInt.zero);
    expect(await _waitMined(await ChainService.requestTestEth(from)), isTrue);
    final funded = await ChainService.balanceWei(from);
    expect(funded, Units.parse('10', 18));

    // 3. A wrong password gets nothing signed.
    final recipient = HdWallet.addressOf(randomBytes(32));
    final amount = Units.parse('1.25', 18);
    final tx = await ChainService.prepare(from: from, to: recipient, amount: amount);
    expect(tx.fee.isEip1559, isTrue, reason: 'Ganache has a base fee');
    expect(tx.gasLimit, 21000);
    await expectLater(
      PaymentService.signAndSend(client: device.client, record: record, password: 'wrong password 1', tx: tx),
      throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', 'bad_proof')),
    );
    expect(await TransactionService.list(), isEmpty);

    // 4. EIP-1559 payment: password + button on the device -> broadcast.
    var buttonPrompts = 0;
    final stages = <PaymentStage>[];
    final sent = await PaymentService.signAndSend(
      client: device.client,
      record: record,
      password: password,
      tx: tx,
      onStage: stages.add,
      onButton: (_) => buttonPrompts++,
    );
    expect(buttonPrompts, 1, reason: 'signing must wait for the button');
    expect(stages, PaymentStage.values);
    expect(await _waitMined(sent.hash), isTrue);
    expect(await ChainService.balanceWei(recipient), amount);
    final spent = funded - await ChainService.balanceWei(from);
    expect(spent > amount, isTrue);
    expect(spent <= amount + tx.maxFeeWei, isTrue);
    final history = await TransactionService.refreshStatuses();
    expect(history.single.hash, sent.hash);
    expect(history.single.status, 'Success');

    // 5. ERC-20: deploy a 6-decimals token, mint to the wallet, add it.
    final tokenAddr = await _deployToken('Test USD', 'TUSD', 6);
    await _mint(tokenAddr, from, Units.parse('500', 6));
    final token = await ChainService.tokenInfo(tokenAddr);
    expect(token.symbol, 'TUSD');
    expect(token.decimals, 6);
    expect(token.name, 'Test USD');
    await TokenService.add(chainId!, token);
    final assets = await Portfolio.load(from);
    expect(assets.last.token!.address, token.address);
    expect(assets.last.balance, Units.parse('500', 6));

    // 6. Token payment, signed by the device.
    final tokenTx = await ChainService.prepare(
        from: from, to: recipient, amount: Units.parse('123.45', 6), token: token, speed: FeeSpeed.fast);
    expect(tokenTx.gasLimit > 21000, isTrue);
    final tokenSent = await PaymentService.signAndSend(
        client: device.client, record: record, password: password, tx: tokenTx);
    expect(await _waitMined(tokenSent.hash), isTrue);
    expect(await ChainService.tokenBalance(token, recipient), Units.parse('123.45', 6));
    expect(await ChainService.tokenBalance(token, from), Units.parse('376.55', 6));
    expect(tokenSent.symbol, 'TUSD');

    // 7. More tokens than the wallet holds is refused before signing.
    await expectLater(
      ChainService.prepare(from: from, to: recipient, amount: Units.parse('1000', 6), token: token),
      throwsA(isA<ChainException>()),
    );

    // 8. A node on another chain than the selected network: nothing is signed.
    final other = chainId == 1337 ? 31337 : 1337;
    ChainService.configure(Networks.local(rpc, chainId: other));
    final wrongChain = PreparedTx(
      network: ChainService.network,
      from: from,
      to: recipient,
      amount: BigInt.one,
      gasLimit: 21000,
      fee: tx.fee,
      nonce: 0,
    );
    var prompts = 0;
    await expectLater(
      PaymentService.signAndSend(
          client: device.client, record: record, password: password, tx: wrongChain, onButton: (_) => prompts++),
      throwsA(isA<ChainException>()),
    );
    expect(prompts, 0);
  }, skip: chainId != null ? null : 'no local dev chain at $rpc (cd local-chain; npm run chain)');
}
