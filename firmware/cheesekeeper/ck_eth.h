// Ethereum transaction parsing for the CheeseKeeper device (protocol 3).
//
// The phone sends the device the exact unsigned transaction bytes. The device
// hashes them itself (keccak-256), decodes them with a strict RLP parser and
// signs only what it can fully understand: a plain ETH transfer or an ERC-20
// transfer(recipient, amount). Contract calls, token approvals, contract
// creation, unprotected (pre-EIP-155) transactions and anything malformed are
// refused. So a compromised phone cannot use the device as a "sign any hash"
// oracle, cannot get it to sign approvals or permits (the usual wallet-drainer
// tricks) and cannot hide what is being signed from the device's own log.
//
// Pure C++ with no platform dependencies: it runs on the ESP32 and in ck_sim.
#pragma once

#include <stddef.h>
#include <stdint.h>

namespace ck {

constexpr size_t MAX_TX = 400;  // longest unsigned transaction accepted (bytes)

// Keccak-256 as used by Ethereum (original Keccak padding, not SHA3-256).
void keccak256(const uint8_t* in, size_t len, uint8_t out[32]);

struct TxSummary {
  uint8_t type = 0;           // 0 = legacy (EIP-155), 2 = EIP-1559
  uint64_t chainId = 0;
  uint64_t nonce = 0;
  uint64_t gasLimit = 0;
  uint8_t to[20] = {0};       // transaction target (the token contract for ERC-20)
  bool token = false;         // ERC-20 transfer(recipient, amount)
  uint8_t recipient[20] = {0};// who receives the funds
  uint8_t amount[32] = {0};   // wei, or token base units (big-endian)
  uint8_t maxFee[32] = {0};   // gasLimit * (maxFeePerGas or gasPrice), in wei
};

// Decodes an unsigned transaction (the bytes whose keccak-256 gets signed) and
// applies the signing policy. Returns nullptr if it may be signed, otherwise
// the error code to report: "bad_tx" (malformed or non-canonical encoding) or
// "unsupported_tx" (well-formed, but not something this wallet signs).
const char* parseTransaction(const uint8_t* tx, size_t len, TxSummary& out);

// Big-endian 256-bit unsigned integer -> decimal. out: at least 79 bytes.
void u256ToDecimal(const uint8_t v[32], char* out);
// out: at least 21 bytes.
void u64ToDecimal(uint64_t v, char* out);

// Base units -> decimal number with `decimals` places, trailing zeros trimmed
// ("1.5", "0.000021", "42"). out: at least 82 bytes.
void formatUnits(const uint8_t v[32], unsigned decimals, char* out);

// EIP-55 mixed-case address "0x...". out: 43 bytes.
void checksumAddress(const uint8_t addr[20], char* out);

// Lower-case address "0x...". out: 43 bytes.
void hexAddress(const uint8_t addr[20], char* out);

// Symbol and decimals of a token the device knows (the issuers' official
// deployments), or nullptr: an unknown token's symbol could be anything.
const char* knownTokenSymbol(uint64_t chainId, const uint8_t contract[20], unsigned* decimals);

// Display name of a well-known chain ("Sepolia testnet"), or nullptr.
const char* knownChainName(uint64_t chainId);

// One human-readable description for the device's own display / log, e.g.
// "Send 0.5 ETH to 0xAb..Cd on Sepolia testnet (chain 11155111), max fee
// 0.000042 ETH, nonce 4".
void describeTransaction(const TxSummary& s, char* out, size_t outLen);

}  // namespace ck
