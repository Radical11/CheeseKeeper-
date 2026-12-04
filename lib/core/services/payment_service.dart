// A payment end to end: the prepared transaction is hashed on the phone,
// signed by the CheeseKeeper (password + button), assembled into a raw
// transaction and broadcast. The private key is never on the phone.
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
    onStage?.call(PaymentStage.waitingForDevice);
    final signature = await WalletService.signHash(
      client: client,
      record: record,
      password: password,
      hash: unsigned.hash,
      onButton: onButton,
    );
    // Also checks the device signed with the wallet's key.
    final raw = DeviceSigner.assemble(unsigned, signature, record.publicKey);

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
