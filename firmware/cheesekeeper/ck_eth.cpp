#include "ck_eth.h"

#include <stdio.h>
#include <string.h>

namespace ck {

// ------------------------------------------------------------------ keccak --

namespace {

inline uint64_t rotl64(uint64_t x, int n) { return (x << n) | (x >> (64 - n)); }

void keccakF1600(uint64_t st[25]) {
  static const uint64_t rc[24] = {
      0x0000000000000001ULL, 0x0000000000008082ULL, 0x800000000000808aULL, 0x8000000080008000ULL,
      0x000000000000808bULL, 0x0000000080000001ULL, 0x8000000080008081ULL, 0x8000000000008009ULL,
      0x000000000000008aULL, 0x0000000000000088ULL, 0x0000000080008009ULL, 0x000000008000000aULL,
      0x000000008000808bULL, 0x800000000000008bULL, 0x8000000000008089ULL, 0x8000000000008003ULL,
      0x8000000000008002ULL, 0x8000000000000080ULL, 0x000000000000800aULL, 0x800000008000000aULL,
      0x8000000080008081ULL, 0x8000000000008080ULL, 0x0000000080000001ULL, 0x8000000080008008ULL};
  static const int rotc[24] = {1,  3,  6,  10, 15, 21, 28, 36, 45, 55, 2,  14,
                               27, 41, 56, 8,  25, 43, 62, 18, 39, 61, 20, 44};
  static const int piln[24] = {10, 7,  11, 17, 18, 3, 5,  16, 8,  21, 24, 4,
                               15, 23, 19, 13, 12, 2, 20, 14, 22, 9,  6,  1};
  uint64_t bc[5], t;
  for (int round = 0; round < 24; round++) {
    for (int i = 0; i < 5; i++) bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
    for (int i = 0; i < 5; i++) {
      t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1);
      for (int j = 0; j < 25; j += 5) st[j + i] ^= t;
    }
    t = st[1];
    for (int i = 0; i < 24; i++) {
      int j = piln[i];
      bc[0] = st[j];
      st[j] = rotl64(t, rotc[i]);
      t = bc[0];
    }
    for (int j = 0; j < 25; j += 5) {
      for (int i = 0; i < 5; i++) bc[i] = st[j + i];
      for (int i = 0; i < 5; i++) st[j + i] ^= (~bc[(i + 1) % 5]) & bc[(i + 2) % 5];
    }
    st[0] ^= rc[round];
  }
}

inline void xorByte(uint64_t st[25], size_t i, uint8_t b) {
  st[i >> 3] ^= static_cast<uint64_t>(b) << (8 * (i & 7));
}

}  // namespace

void keccak256(const uint8_t* in, size_t len, uint8_t out[32]) {
  const size_t rate = 136;  // 1600 - 2*256 bits
  uint64_t st[25] = {0};
  size_t pos = 0;
  for (size_t i = 0; i < len; i++) {
    xorByte(st, pos++, in[i]);
    if (pos == rate) {
      keccakF1600(st);
      pos = 0;
    }
  }
  xorByte(st, pos, 0x01);  // Keccak padding (SHA3-256 would use 0x06)
  xorByte(st, rate - 1, 0x80);
  keccakF1600(st);
  for (size_t i = 0; i < 32; i++) out[i] = static_cast<uint8_t>(st[i >> 3] >> (8 * (i & 7)));
  memset(st, 0, sizeof(st));
}

// --------------------------------------------------------------------- RLP --

namespace {

struct Item {
  bool list = false;
  const uint8_t* data = nullptr;
  size_t len = 0;
};

// Reads one RLP item from [p, end). Strict: every non-canonical encoding
// (long form for short data, leading zeros in lengths, a single byte below
// 0x80 wrapped as a string) is rejected, so one transaction has exactly one
// valid encoding.
bool readItem(const uint8_t*& p, const uint8_t* end, Item& it) {
  if (p >= end) return false;
  uint8_t b = *p++;
  if (b < 0x80) {
    it.list = false;
    it.data = p - 1;
    it.len = 1;
    return true;
  }
  bool list = b >= 0xc0;
  size_t n = b - (list ? 0xc0 : 0x80);
  size_t len;
  if (n <= 55) {
    len = n;
  } else {
    size_t ll = n - 55;  // bytes of length that follow
    if (ll > 2 || static_cast<size_t>(end - p) < ll || p[0] == 0) return false;
    len = 0;
    for (size_t i = 0; i < ll; i++) len = (len << 8) | p[i];
    p += ll;
    if (len < 56) return false;
  }
  if (static_cast<size_t>(end - p) < len) return false;
  if (!list && len == 1 && p[0] < 0x80) return false;
  it.list = list;
  it.data = p;
  it.len = len;
  p += len;
  return true;
}

// Unsigned integer (at most 256 bits, no leading zero bytes) -> big-endian 32 bytes.
bool readUint(const uint8_t*& p, const uint8_t* end, uint8_t out[32]) {
  Item it;
  if (!readItem(p, end, it) || it.list || it.len > 32) return false;
  if (it.len > 0 && it.data[0] == 0) return false;
  memset(out, 0, 32);
  if (it.len) memcpy(out + 32 - it.len, it.data, it.len);
  return true;
}

bool readU64(const uint8_t*& p, const uint8_t* end, uint64_t& v) {
  uint8_t b[32];
  if (!readUint(p, end, b)) return false;
  for (int i = 0; i < 24; i++) {
    if (b[i]) return false;
  }
  v = 0;
  for (int i = 24; i < 32; i++) v = (v << 8) | b[i];
  return true;
}

bool allZero(const uint8_t* b, size_t n) {
  uint8_t acc = 0;
  for (size_t i = 0; i < n; i++) acc |= b[i];
  return acc == 0;
}

// out = a * b; false if the product does not fit in 256 bits.
bool mulU256U64(const uint8_t a[32], uint64_t b, uint8_t out[32]) {
  uint32_t acc[40] = {0};  // little-endian byte columns
  for (int i = 0; i < 32; i++) {
    uint32_t ai = a[31 - i];
    if (!ai) continue;
    for (int j = 0; j < 8; j++) acc[i + j] += ai * static_cast<uint32_t>((b >> (8 * j)) & 0xff);
  }
  uint32_t carry = 0;
  for (int k = 0; k < 40; k++) {
    uint32_t v = acc[k] + carry;
    acc[k] = v & 0xff;
    carry = v >> 8;
  }
  if (carry) return false;
  for (int k = 32; k < 40; k++) {
    if (acc[k]) return false;
  }
  for (int k = 0; k < 32; k++) out[31 - k] = static_cast<uint8_t>(acc[k]);
  return true;
}

const uint8_t TRANSFER_SELECTOR[4] = {0xa9, 0x05, 0x9c, 0xbb};  // transfer(address,uint256)

}  // namespace

const char* parseTransaction(const uint8_t* tx, size_t len, TxSummary& s) {
  s = TxSummary();
  if (tx == nullptr || len == 0 || len > MAX_TX) return "bad_tx";
  const uint8_t* p = tx;
  const uint8_t* end = tx + len;
  if (tx[0] == 0x02) {
    s.type = 2;
    p++;
  } else if (tx[0] >= 0xc0) {
    s.type = 0;
  } else if (tx[0] < 0x80) {
    return "unsupported_tx";  // other typed transactions (EIP-2930, blob, set-code, ...)
  } else {
    return "bad_tx";
  }
  Item outer;
  if (!readItem(p, end, outer) || !outer.list || p != end) return "bad_tx";
  const uint8_t* q = outer.data;
  const uint8_t* qe = outer.data + outer.len;

  uint8_t tip[32], feePerGas[32], value[32];
  Item to, data;
  if (s.type == 2) {
    Item accessList;
    if (!readU64(q, qe, s.chainId) || !readU64(q, qe, s.nonce) || !readUint(q, qe, tip) ||
        !readUint(q, qe, feePerGas) || !readU64(q, qe, s.gasLimit) || !readItem(q, qe, to) ||
        to.list || !readUint(q, qe, value) || !readItem(q, qe, data) || data.list ||
        !readItem(q, qe, accessList) || !accessList.list || q != qe) {
      return "bad_tx";
    }
    if (accessList.len != 0) return "unsupported_tx";
  } else {
    if (!readU64(q, qe, s.nonce) || !readUint(q, qe, feePerGas) || !readU64(q, qe, s.gasLimit) ||
        !readItem(q, qe, to) || to.list || !readUint(q, qe, value) || !readItem(q, qe, data) ||
        data.list) {
      return "bad_tx";
    }
    // Without the EIP-155 chain id the signature would be valid on every chain.
    if (q == qe) return "unsupported_tx";
    Item r, sv;
    if (!readU64(q, qe, s.chainId) || !readItem(q, qe, r) || r.list || r.len != 0 ||
        !readItem(q, qe, sv) || sv.list || sv.len != 0 || q != qe) {
      return "bad_tx";
    }
  }
  if (s.chainId == 0) return "unsupported_tx";
  if (to.len == 0) return "unsupported_tx";  // contract creation
  if (to.len != 20) return "bad_tx";
  memcpy(s.to, to.data, 20);
  if (!mulU256U64(feePerGas, s.gasLimit, s.maxFee)) return "unsupported_tx";

  if (data.len == 0) {  // plain transfer of the chain's coin
    s.token = false;
    memcpy(s.recipient, s.to, 20);
    memcpy(s.amount, value, 32);
    return nullptr;
  }
  // ERC-20 transfer(address recipient, uint256 amount), sending no ETH along.
  if (data.len == 68 && memcmp(data.data, TRANSFER_SELECTOR, 4) == 0 &&
      allZero(data.data + 4, 12) && allZero(value, 32)) {
    s.token = true;
    memcpy(s.recipient, data.data + 16, 20);
    memcpy(s.amount, data.data + 36, 32);
    return nullptr;
  }
  // Anything else (approve, permit, swaps, arbitrary contract calls) would be
  // signed blind: refuse it.
  return "unsupported_tx";
}

// -------------------------------------------------------------- formatting --

void u256ToDecimal(const uint8_t v[32], char* out) {
  uint8_t t[32];
  memcpy(t, v, 32);
  char rev[80];
  size_t n = 0;
  while (!allZero(t, 32)) {
    uint32_t rem = 0;
    for (int i = 0; i < 32; i++) {
      uint32_t cur = (rem << 8) | t[i];
      t[i] = static_cast<uint8_t>(cur / 10);
      rem = cur % 10;
    }
    rev[n++] = static_cast<char>('0' + rem);
  }
  if (n == 0) rev[n++] = '0';
  for (size_t i = 0; i < n; i++) out[i] = rev[n - 1 - i];
  out[n] = 0;
}

void formatUnits(const uint8_t v[32], unsigned decimals, char* out) {
  char dec[80];
  u256ToDecimal(v, dec);
  if (decimals > 77) decimals = 77;
  size_t len = strlen(dec);
  if (decimals == 0) {
    memcpy(out, dec, len + 1);
    return;
  }
  char intPart[80], frac[80];
  if (len <= decimals) {
    intPart[0] = '0';
    intPart[1] = 0;
    size_t pad = decimals - len;
    memset(frac, '0', pad);
    memcpy(frac + pad, dec, len + 1);
  } else {
    memcpy(intPart, dec, len - decimals);
    intPart[len - decimals] = 0;
    memcpy(frac, dec + len - decimals, decimals + 1);
  }
  size_t f = strlen(frac);
  while (f > 0 && frac[f - 1] == '0') frac[--f] = 0;
  if (f == 0) {
    memcpy(out, intPart, strlen(intPart) + 1);
  } else {
    snprintf(out, 82, "%s.%s", intPart, frac);
  }
}

void hexAddress(const uint8_t addr[20], char* out) {
  static const char* digits = "0123456789abcdef";
  out[0] = '0';
  out[1] = 'x';
  for (int i = 0; i < 20; i++) {
    out[2 + 2 * i] = digits[addr[i] >> 4];
    out[3 + 2 * i] = digits[addr[i] & 0x0f];
  }
  out[42] = 0;
}

void checksumAddress(const uint8_t addr[20], char* out) {
  hexAddress(addr, out);
  uint8_t h[32];
  keccak256(reinterpret_cast<const uint8_t*>(out + 2), 40, h);
  for (int i = 0; i < 40; i++) {
    char& c = out[2 + i];
    uint8_t nibble = (i & 1) ? (h[i / 2] & 0x0f) : (h[i / 2] >> 4);
    if (c >= 'a' && c <= 'f' && nibble >= 8) c = static_cast<char>(c - 'a' + 'A');
  }
}

void u64ToDecimal(uint64_t v, char* out) {
  char rev[24];
  size_t n = 0;
  do {
    rev[n++] = static_cast<char>('0' + v % 10);
    v /= 10;
  } while (v);
  for (size_t i = 0; i < n; i++) out[i] = rev[n - 1 - i];
  out[n] = 0;
}

namespace {

struct KnownToken {
  uint64_t chainId;
  const char* address;  // lower case
  const char* symbol;
  unsigned decimals;
};

// Same list as lib/core/chain/erc20.dart (issuers' official deployments).
const KnownToken KNOWN_TOKENS[] = {
    {1, "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48", "USDC", 6},
    {1, "0xdac17f958d2ee523a2206206994597c13d831ec7", "USDT", 6},
    {1, "0x6b175474e89094c44da98b954eedeac495271d0f", "DAI", 18},
    {11155111, "0x1c7d4b196cb0c7b01d743fbc6116a902379c7238", "USDC", 6},
};

const char* chainName(uint64_t id) {
  switch (id) {
    case 1: return "Ethereum MAINNET";
    case 11155111: return "Sepolia testnet";
    case 17000: return "Holesky testnet";
    case 1337:
    case 31337: return "a local dev chain";
    default: return nullptr;
  }
}

}  // namespace

const char* knownTokenSymbol(uint64_t chainId, const uint8_t contract[20], unsigned* decimals) {
  char lower[43];
  hexAddress(contract, lower);
  for (const KnownToken& t : KNOWN_TOKENS) {
    if (t.chainId == chainId && strcmp(t.address, lower) == 0) {
      if (decimals) *decimals = t.decimals;
      return t.symbol;
    }
  }
  return nullptr;
}

const char* knownChainName(uint64_t chainId) { return chainName(chainId); }

void describeTransaction(const TxSummary& s, char* out, size_t outLen) {
  char amount[82], fee[82], rcpt[43], contract[43], chainId[24], nonce[24];
  checksumAddress(s.recipient, rcpt);
  checksumAddress(s.to, contract);
  formatUnits(s.maxFee, 18, fee);
  u64ToDecimal(s.chainId, chainId);
  u64ToDecimal(s.nonce, nonce);
  const char* chain = chainName(s.chainId);
  char where[64];
  if (chain) {
    snprintf(where, sizeof(where), "%s (chain %s)", chain, chainId);
  } else {
    snprintf(where, sizeof(where), "chain %s", chainId);
  }
  const char* coin = chain ? "ETH" : "native coin";
  if (!s.token) {
    formatUnits(s.amount, 18, amount);
    snprintf(out, outLen, "Send %s %s to %s on %s. Max fee %s %s, nonce %s.", amount, coin, rcpt,
             where, fee, coin, nonce);
    return;
  }
  unsigned decimals = 0;
  const char* symbol = knownTokenSymbol(s.chainId, s.to, &decimals);
  if (symbol) {
    formatUnits(s.amount, decimals, amount);
    snprintf(out, outLen, "Send %s %s (token %s) to %s on %s. Max fee %s %s, nonce %s.", amount,
             symbol, contract, rcpt, where, fee, coin, nonce);
  } else {
    u256ToDecimal(s.amount, amount);
    snprintf(out, outLen,
             "Send %s base units of UNKNOWN token %s to %s on %s. Max fee %s %s, nonce %s.",
             amount, contract, rcpt, where, fee, coin, nonce);
  }
}

}  // namespace ck
