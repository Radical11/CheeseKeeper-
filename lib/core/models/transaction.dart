/// A transaction this wallet sent, kept locally for the History screen.
class WalletTransaction {
  WalletTransaction({
    required this.hash,
    required this.from,
    required this.to,
    required this.amount,
    required this.timestamp,
    required this.status,
    required this.chainId,
    this.symbol = 'ETH',
    this.decimals = 18,
    this.token,
    this.nonce,
    this.feeWei,
  });

  final String hash;
  final String from;

  /// The recipient (for a token transfer: the token recipient).
  final String to;

  /// In the asset's smallest unit.
  final BigInt amount;
  final DateTime timestamp;
  final String status; // Pending | Success | Failed
  final int chainId;
  final String symbol;
  final int decimals;

  /// Token contract, null for ETH.
  final String? token;
  final int? nonce;

  /// Expected network fee at signing time.
  final BigInt? feeWei;

  WalletTransaction copyWith({String? status}) => WalletTransaction(
        hash: hash,
        from: from,
        to: to,
        amount: amount,
        timestamp: timestamp,
        status: status ?? this.status,
        chainId: chainId,
        symbol: symbol,
        decimals: decimals,
        token: token,
        nonce: nonce,
        feeWei: feeWei,
      );

  Map<String, dynamic> toMap() => {
        'hash': hash,
        'from': from,
        'to': to,
        'amount': amount.toString(),
        'timestamp': timestamp.toIso8601String(),
        'status': status,
        'chainId': chainId,
        'symbol': symbol,
        'decimals': decimals,
        if (token != null) 'token': token,
        if (nonce != null) 'nonce': nonce,
        if (feeWei != null) 'fee': feeWei.toString(),
      };

  factory WalletTransaction.fromMap(Map<String, dynamic> map) => WalletTransaction(
        hash: map['hash'] as String,
        from: map['from'] as String,
        to: map['to'] as String,
        // 'valueWei' is the 1.x field name
        amount: BigInt.parse(map['amount'] as String? ?? map['valueWei'] as String? ?? '0'),
        timestamp: DateTime.parse(map['timestamp'] as String),
        status: map['status'] as String,
        chainId: map['chainId'] as int? ?? 1337,
        symbol: map['symbol'] as String? ?? 'ETH',
        decimals: map['decimals'] as int? ?? 18,
        token: map['token'] as String?,
        nonce: map['nonce'] as int?,
        feeWei: map['fee'] == null ? null : BigInt.parse(map['fee'] as String),
      );
}
