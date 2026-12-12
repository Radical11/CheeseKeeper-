import '../chain/erc20.dart';
import '../chain/networks.dart';
import 'chain_service.dart';
import 'token_service.dart';

/// One line of the wallet: the network's coin (token == null) or an ERC-20.
class AssetBalance {
  AssetBalance(this.token, this.balance);

  final TokenInfo? token;

  /// Null when the balance could not be read.
  final BigInt? balance;

  bool get isNative => token == null;
  String symbol(EvmNetwork n) => token?.symbol ?? n.symbol;
  int get decimals => token?.decimals ?? 18;
  String get key => token?.address.toLowerCase() ?? 'native';
}

class Portfolio {
  Portfolio._();

  /// ETH first, then the network's tokens. Throws ChainException when the
  /// node is unreachable; a single token that fails just has no balance.
  static Future<List<AssetBalance>> load(String address) async {
    final net = ChainService.network;
    final tokens = await TokenService.tokens(net.chainId);
    final eth = await ChainService.balanceWei(address);
    final balances = await Future.wait(tokens.map((t) => ChainService.tokenBalance(t, address)
        .then<BigInt?>((v) => v, onError: (Object _) => null)));
    return [
      AssetBalance(null, eth),
      for (var i = 0; i < tokens.length; i++) AssetBalance(tokens[i], balances[i]),
    ];
  }
}
