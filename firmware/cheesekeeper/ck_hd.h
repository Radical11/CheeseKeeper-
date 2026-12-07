// Recovery phrase and key derivation on the device itself (BIP-39, BIP-32,
// BIP-44 path m/44'/60'/0'/0/0), so a new wallet's seed never exists
// anywhere but inside the CheeseKeeper and on the user's paper.
//
// Portable like ck_core: the same code runs on the ESP32 and in the PC build
// the tests use. The hashes (SHA-256, SHA-512, RIPEMD-160) are implemented
// here; the only elliptic-curve operation needed, the secp256k1 public key of
// a private key, comes from the platform (PSA on the ESP32).
#pragma once

#include <stddef.h>
#include <stdint.h>

namespace ck {

class Platform;

constexpr size_t MNEMONIC_WORDS = 12;       // 128 bits of entropy + 4-bit checksum
constexpr size_t MNEMONIC_MAX = 12 * 9;     // longest phrase, words + spaces + NUL
constexpr size_t SEED_LEN = 64;

// ---------------------------------------------------------------- hashes --

struct Sha256 {
  uint32_t h[8];
  uint8_t buf[64];
  uint64_t len;
  void init();
  void update(const uint8_t* data, size_t n);
  void final(uint8_t out[32]);
};

struct Sha512 {
  uint64_t h[8];
  uint8_t buf[128];
  uint64_t len;
  void init();
  void update(const uint8_t* data, size_t n);
  void final(uint8_t out[64]);
};

void sha256(const uint8_t* msg, size_t len, uint8_t out[32]);
void sha512(const uint8_t* msg, size_t len, uint8_t out[64]);
void ripemd160(const uint8_t* msg, size_t len, uint8_t out[20]);
void hmacSha512(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                uint8_t out[64]);
// PBKDF2-HMAC-SHA512 with a 64-byte output (one block), as BIP-39 uses it.
void pbkdf2Sha512(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t out[64]);

// ---------------------------------------------------------------- BIP-39 --

// Word i (0..2047) of the English list into out (at least 9 bytes).
void bip39Word(uint16_t i, char out[9]);
// The index of a word, or -1.
int bip39Index(const char* word);
// 16 bytes of entropy -> 12 word indices (the last word carries the checksum).
void bip39FromEntropy(const uint8_t entropy[16], uint16_t words[MNEMONIC_WORDS]);
// True if the 12 words carry a valid checksum.
bool bip39Valid(const uint16_t words[MNEMONIC_WORDS]);
// "word word ... word" (single spaces); returns its length.
size_t bip39Sentence(const uint16_t words[MNEMONIC_WORDS], char out[MNEMONIC_MAX]);
// The 64-byte seed of the phrase (no passphrase).
void bip39Seed(const uint16_t words[MNEMONIC_WORDS], uint8_t seed[SEED_LEN]);

// ---------------------------------------------------------------- BIP-32 --

// What the device derives from a seed.
struct EthAccount {
  uint8_t priv[32];       // m/44'/60'/0'/0/0: the wallet key
  uint8_t pub[65];        // its uncompressed public key
  uint8_t acctPub[33];    // m/44'/60'/0': account key MetaMask reads (compressed)
  uint8_t acctChain[32];  // ... and its chain code
  uint32_t parentFp;      // fingerprint of m/44'/60'
  uint32_t masterFp;      // fingerprint of m
};

// Derives the account above. Returns false on a (practically impossible)
// invalid child key or a platform error; `out` is wiped then.
bool deriveEthAccount(Platform& p, const uint8_t seed[SEED_LEN], EthAccount& out);

// out = a + b mod n (secp256k1 group order). Returns false if the sum is 0.
// a must be < n; returns false too if b >= n (an invalid BIP-32 child).
bool addModN(const uint8_t a[32], const uint8_t b[32], uint8_t out[32]);

// Known-answer tests of the hashes and of the BIP-39 checksum (fast enough to
// run at every boot).
bool hdSelfTest();

}  // namespace ck
