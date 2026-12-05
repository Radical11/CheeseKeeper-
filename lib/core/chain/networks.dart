// The EVM networks the wallet can use. A preset's chain id is fixed: the app
// refuses to sign if the RPC node reports a different one, so a misconfigured
// or malicious node cannot make you sign a transaction for another chain.
class EvmNetwork {
  const EvmNetwork({
    required this.key,
    required this.name,
    required this.chainId,
    required this.rpcUrl,
    this.symbol = 'ETH',
    this.explorer,
    this.faucet,
    this.isTestnet = true,
    this.isLocal = false,
  });

  /// Stable identifier stored in preferences: local, sepolia, mainnet, custom.
  final String key;
  final String name;
  final int chainId;
  final String rpcUrl;
  final String symbol;
  final String? explorer;
  final String? faucet;
  final bool isTestnet;
  final bool isLocal;

  bool get isCustom => key == 'custom';
  bool get realFunds => !isTestnet && !isLocal;

  String? txUrl(String hash) => explorer == null ? null : '$explorer/tx/$hash';
  String? addressUrl(String address) => explorer == null ? null : '$explorer/address/$address';

  EvmNetwork withRpc(String url, {int? chainId, String? name}) => EvmNetwork(
        key: key,
        name: name ?? this.name,
        chainId: chainId ?? this.chainId,
        rpcUrl: url,
        symbol: symbol,
        explorer: explorer,
        faucet: faucet,
        isTestnet: isTestnet,
        isLocal: isLocal,
      );

  Map<String, dynamic> toJson() => {'key': key, 'rpc': rpcUrl, 'chainId': chainId, 'name': name};
}

class Networks {
  Networks._();

  static const sepolia = EvmNetwork(
    key: 'sepolia',
    name: 'Sepolia testnet',
    chainId: 11155111,
    rpcUrl: 'https://ethereum-sepolia-rpc.publicnode.com',
    explorer: 'https://sepolia.etherscan.io',
    faucet: 'https://cloud.google.com/application/web3/faucet/ethereum/sepolia',
  );

  static const mainnet = EvmNetwork(
    key: 'mainnet',
    name: 'Ethereum',
    chainId: 1,
    rpcUrl: 'https://ethereum-rpc.publicnode.com',
    explorer: 'https://etherscan.io',
    isTestnet: false,
  );

  /// Ganache (1337) by default; Hardhat/Anvil (31337) are accepted too.
  static EvmNetwork local(String rpcUrl, {int chainId = 1337}) => EvmNetwork(
        key: 'local',
        name: chainId == 31337 ? 'Local Hardhat/Anvil' : 'Local Ganache',
        chainId: chainId,
        rpcUrl: rpcUrl,
        isLocal: true,
      );

  static EvmNetwork custom(String rpcUrl, int chainId) {
    final known = byChainId(chainId);
    return EvmNetwork(
      key: 'custom',
      name: known != null ? '${known.name} (custom node)' : 'Chain $chainId',
      chainId: chainId,
      rpcUrl: rpcUrl,
      explorer: known?.explorer,
      isTestnet: known?.isTestnet ?? true,
      isLocal: isLocalChainId(chainId),
    );
  }

  static bool isLocalChainId(int id) => id == 1337 || id == 31337;

  static EvmNetwork? byChainId(int id) => switch (id) {
        1 => mainnet,
        11155111 => sepolia,
        _ => null,
      };

  /// Plain http is allowed only for a node on this machine or the local
  /// network (Ganache during development). Anything else must use https so
  /// balances and transactions cannot be tampered with on the way.
  static String? rpcUrlProblem(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      return 'Enter a URL like https://rpc.example.org or http://192.168.1.50:8545';
    }
    if (uri.scheme == 'http' && !isPrivateHost(uri.host)) {
      return 'Use https for a node on the internet (plain http is allowed only on your own network).';
    }
    return null;
  }

  static bool isPrivateHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h.endsWith('.local') || h.endsWith('.localhost') || h == '::1' || h == '[::1]') {
      return true;
    }
    final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)\.(\d+)$').firstMatch(h);
    if (m == null) return false;
    final a = int.parse(m.group(1)!), b = int.parse(m.group(2)!);
    return a == 127 || a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31);
  }
}
