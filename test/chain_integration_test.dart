// End-to-end payment on a real local blockchain:
//   setup (pair device, seal vault) -> faucet -> unlock with password +
//   button -> sign on the "phone" -> broadcast -> mined -> balances check.
//
// Needs a local dev node; skipped when none is reachable:
//   cd local-chain; npm install; npm run chain
// Override the node with CK_RPC_URL=http://host:8545.
import 'dart:convert';
import 'dart:io';

import 'package:cheese_keeper/core/crypto/ck_crypto.dart';
import 'package:cheese_keeper/core/device/ck_protocol.dart';
import 'package:cheese_keeper/core/services/chain_service.dart';
import 'package:cheese_keeper/core/services/wallet_service.dart';
import 'package:cheese_keeper/core/wallet/hd_wallet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/device_harness.dart';

Future<bool> _nodeUp(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req = await client.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'eth_chainId', 'params': []}));
    final resp = await req.close().timeout(const Duration(seconds: 3));
    final body = jsonDecode(await resp.transform(utf8.decoder).join()) as Map<String, dynamic>;
    final id = int.parse((body['result'] as String).substring(2), radix: 16);
    return id == 1337 || id == 31337;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

Future<bool> _waitMined(String hash) async {
  for (var i = 0; i < 60; i++) {
    final s = await ChainService.receiptStatus(hash);
    if (s != null) return s;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  throw StateError('transaction $hash not mined');
}

void main() async {
  final rpc = Platform.environment['CK_RPC_URL'] ?? 'http://127.0.0.1:8545';
  final up = await _nodeUp(rpc);

  test('pay from a CheeseKeeper wallet on a local chain', () async {
    SharedPreferences.setMockInitialValues({});
    ChainService.configure(rpc);
    final DeviceHarness device = firmwareSimAvailable
        ? await FirmwareSimHarness.start(const DeviceOptions(autoButton: true))
        : await DartSimHarness.start(const DeviceOptions(autoButton: true));
    addTearDown(device.close);

    // 1. Setup: fresh wallet, paired with the device.
    const password = 'correct horse 42';
    final mnemonic = HdWallet.generateMnemonic();
    final vault = await WalletService.createWallet(
      client: device.client,
      password: password,
      secrets: WalletSecrets(privateKey: HdWallet.privateKeyFromMnemonic(mnemonic), mnemonic: mnemonic),
      deviceId: 'test-device',
      iterations: 1000,
    );
    expect((await WalletService.loadVault())!.address, vault.address);

    // 2. Fund it from the dev node's faucet account.
    expect(await ChainService.balanceWei(vault.address), BigInt.zero);
    expect(await _waitMined(await ChainService.requestTestEth(vault.address)), isTrue);
    final funded = await ChainService.balanceWei(vault.address);
    expect(funded, EthUnits.parseEther('10'));

    // 3. A wrong password cannot unlock the key, so nothing can be signed.
    await expectLater(
      WalletService.unlock(client: device.client, vault: vault, password: 'wrong password 1'),
      throwsA(isA<CkDeviceException>().having((e) => e.code, 'code', 'bad_proof')),
    );

    // 4. Pay: password + device (auto-pressed button) -> sign -> broadcast.
    final recipient = HdWallet.addressOf(randomBytes(32));
    final amount = EthUnits.parseEther('1.25');
    final fee = await ChainService.quote();
    var buttonPrompts = 0;
    final secrets = await WalletService.unlock(
      client: device.client,
      vault: vault,
      password: password,
      onButton: (_) => buttonPrompts++,
    );
    expect(buttonPrompts, 1, reason: 'unlocking must wait for the button');
    late String hash;
    try {
      hash = await ChainService.sendEth(privateKey: secrets.privateKey, to: recipient, valueWei: amount, fee: fee);
    } finally {
      secrets.dispose();
    }
    expect(secrets.privateKey.every((b) => b == 0), isTrue, reason: 'key wiped after signing');
    expect(await _waitMined(hash), isTrue);

    // 5. Balances moved exactly: amount to the recipient, amount + gas from us.
    expect(await ChainService.balanceWei(recipient), amount);
    final after = await ChainService.balanceWei(vault.address);
    final spent = funded - after;
    expect(spent > amount, isTrue);
    expect(spent <= amount + fee.maxFee, isTrue);
  }, skip: up ? null : 'no local dev chain at $rpc (cd local-chain; npm run chain)');
}
