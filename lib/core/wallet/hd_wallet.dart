// Standard Ethereum key derivation (BIP-39 mnemonic -> BIP-32 -> BIP-44
// path m/44'/60'/0'/0/i), compatible with MetaMask, Ledger, Trezor, Ganache
// and Hardhat. The recovery phrase is the backup: with it the funds can be
// restored even if the phone and the CheeseKeeper are both lost.
import 'dart:typed_data';

import 'package:bip32/bip32.dart' as bip32;
import 'package:bip39/bip39.dart' as bip39;
import 'package:web3dart/web3dart.dart';

import '../crypto/ck_crypto.dart';

class HdWallet {
  static const String ethPathPrefix = "m/44'/60'/0'/0/";

  static String generateMnemonic() => bip39.generateMnemonic(strength: 128);

  static String normalize(String mnemonic) =>
      mnemonic.trim().toLowerCase().split(RegExp(r'\s+')).join(' ');

  static bool isValidMnemonic(String mnemonic) => bip39.validateMnemonic(normalize(mnemonic));

  static Uint8List privateKeyFromMnemonic(String mnemonic, {int index = 0}) {
    final m = normalize(mnemonic);
    if (!bip39.validateMnemonic(m)) {
      throw ArgumentError('Invalid recovery phrase');
    }
    final seed = bip39.mnemonicToSeed(m);
    final node = bip32.BIP32.fromSeed(seed).derivePath('$ethPathPrefix$index');
    final pk = Uint8List.fromList(node.privateKey!);
    wipe(seed);
    return pk;
  }

  /// Parses a raw 32-byte hex private key (with or without 0x).
  static Uint8List privateKeyFromHex(String hex) {
    final pk = fromHex(hex);
    if (pk.length != 32) throw ArgumentError('A private key is 64 hex characters');
    // Reject 0 and values >= the secp256k1 group order.
    final n = BigInt.parse('fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141', radix: 16);
    final v = BigInt.parse(toHex(pk), radix: 16);
    if (v == BigInt.zero || v >= n) throw ArgumentError('Not a valid secp256k1 private key');
    return pk;
  }

  static String addressOf(Uint8List privateKey) => EthPrivateKey(privateKey).address.hexEip55;
}
