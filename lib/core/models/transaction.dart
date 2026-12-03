/// A transaction this wallet sent, kept locally for the History screen.
class WalletTransaction {
  WalletTransaction({
    required this.hash,
    required this.from,
    required this.to,
    required this.valueWei,
    required this.timestamp,
    required this.status,
    this.chainId,
  });

  final String hash;
  final String from;
  final String to;
  final BigInt valueWei;
  final DateTime timestamp;
  final String status; // Pending | Success | Failed
  final int? chainId;

  WalletTransaction copyWith({String? status}) => WalletTransaction(
        hash: hash,
        from: from,
        to: to,
        valueWei: valueWei,
        timestamp: timestamp,
        status: status ?? this.status,
        chainId: chainId,
      );

  Map<String, dynamic> toMap() => {
        'hash': hash,
        'from': from,
        'to': to,
        'valueWei': valueWei.toString(),
        'timestamp': timestamp.toIso8601String(),
        'status': status,
        if (chainId != null) 'chainId': chainId,
      };

  factory WalletTransaction.fromMap(Map<String, dynamic> map) => WalletTransaction(
        hash: map['hash'] as String,
        from: map['from'] as String,
        to: map['to'] as String,
        valueWei: BigInt.parse(map['valueWei'] as String? ?? '0'),
        timestamp: DateTime.parse(map['timestamp'] as String),
        status: map['status'] as String,
        chainId: map['chainId'] as int?,
      );
}
