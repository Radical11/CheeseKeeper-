// A payment end to end: the unsigned transaction goes to the CheeseKeeper,
// which decodes and hashes it itself and signs after the password and a
// button press; the phone checks the device read it the same way, assembles
// the raw transaction and broadcasts it. The private key is never on the phone.
import '../chain/tx_policy.dart';
import '../crypto/ck_crypto.dart';
import '../device/ck_protocol.dart';
import '../models/transaction.dart';
import '../wallet/device_signer.dart';
import 'chain_service.dart';
import 'transaction_service.dart';
import 'wallet_service.dart';

enum PaymentStage { checkingNetwork, waitingForDevice, broadcasting }

class PaymentService {
  PaymentService._();

  static Future<WalletTransaction> signAndSend({
    required CkClient client,
    required WalletRecord record,
    required String password,
    required PreparedTx tx,
    void Function(PaymentStage stage)? onStage,
    void Function(int timeoutMs)? onButton,
  }) async {
    if (tx.from.toLowerCase() != record.address.toLowerCase()) {
      throw StateError('Transaction is not from this wallet.');
    }
    onStage?.call(PaymentStage.checkingNetwork);
    await ChainService.assertChain(tx.network.chainId);

    final unsigned = tx.unsigned();
    // What the device must report back. Refuses up front what the device
    // would refuse anyway.
    final TxSummary expected;
    try {
      expected = parseUnsignedTx(unsigned.payload);
    } on TxRejected catch (e) {
      throw CkDeviceException(e.code);
    }
    onStage?.call(PaymentStage.waitingForDevice);
    final signed = await WalletService.signTransaction(
      client: client,
      record: record,
      password: password,
      transaction: unsigned.payload,
      onButton: onButton,
    );
    if (signed.summary != expected) throw CkDeviceException('device_mismatch');
    // Also checks the device signed this transaction with the wallet's key.
    final raw = DeviceSigner.assemble(unsigned, signed.signature, record.publicKey);

    onStage?.call(PaymentStage.broadcasting);
    final hash = await ChainService.broadcast(raw);
    final entry = WalletTransaction(
      hash: hash,
      from: record.address,
      to: tx.to,
      amount: tx.amount,
      timestamp: DateTime.now(),
      status: 'Pending',
      chainId: tx.network.chainId,
      symbol: tx.symbol,
      decimals: tx.decimals,
      token: tx.token?.address,
      nonce: tx.nonce,
      feeWei: tx.expectedFeeWei,
    );
    await TransactionService.add(entry);
    return entry;
  }

}
