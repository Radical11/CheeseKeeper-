#include "ck_hd.h"

#include <string.h>

#include "ck_core.h"
#include "ck_words.h"

namespace ck {

namespace {

inline uint32_t rotr32(uint32_t x, unsigned n) { return (x >> n) | (x << (32 - n)); }
inline uint32_t rotl32(uint32_t x, unsigned n) { return (x << n) | (x >> (32 - n)); }
inline uint64_t rotr64(uint64_t x, unsigned n) { return (x >> n) | (x << (64 - n)); }

inline uint32_t be32(const uint8_t* b) {
  return (static_cast<uint32_t>(b[0]) << 24) | (static_cast<uint32_t>(b[1]) << 16) |
         (static_cast<uint32_t>(b[2]) << 8) | b[3];
}
inline uint64_t be64(const uint8_t* b) {
  return (static_cast<uint64_t>(be32(b)) << 32) | be32(b + 4);
}
inline uint32_t le32(const uint8_t* b) {
  return b[0] | (static_cast<uint32_t>(b[1]) << 8) | (static_cast<uint32_t>(b[2]) << 16) |
         (static_cast<uint32_t>(b[3]) << 24);
}
inline void putBe32(uint8_t* b, uint32_t v) {
  b[0] = static_cast<uint8_t>(v >> 24);
  b[1] = static_cast<uint8_t>(v >> 16);
  b[2] = static_cast<uint8_t>(v >> 8);
  b[3] = static_cast<uint8_t>(v);
}
inline void putBe64(uint8_t* b, uint64_t v) {
  putBe32(b, static_cast<uint32_t>(v >> 32));
  putBe32(b + 4, static_cast<uint32_t>(v));
}
inline void putLe32(uint8_t* b, uint32_t v) {
  b[0] = static_cast<uint8_t>(v);
  b[1] = static_cast<uint8_t>(v >> 8);
  b[2] = static_cast<uint8_t>(v >> 16);
  b[3] = static_cast<uint8_t>(v >> 24);
}

// ---------------------------------------------------------------- SHA-256 --

const uint32_t K256[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

void sha256Block(uint32_t h[8], const uint8_t* p) {
  uint32_t w[64];
  for (int i = 0; i < 16; i++) w[i] = be32(p + 4 * i);
  for (int i = 16; i < 64; i++) {
    uint32_t s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
    uint32_t s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], k = h[7];
  for (int i = 0; i < 64; i++) {
    uint32_t t1 = k + (rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)) + ((e & f) ^ (~e & g)) +
                  K256[i] + w[i];
    uint32_t t2 = (rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
    k = g;
    g = f;
    f = e;
    e = d + t1;
    d = c;
    c = b;
    b = a;
    a = t1 + t2;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
  h[5] += f;
  h[6] += g;
  h[7] += k;
  secureZero(w, sizeof(w));
}

// ---------------------------------------------------------------- SHA-512 --

const uint64_t K512[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
    0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL};

void sha512Block(uint64_t h[8], const uint8_t* p) {
  uint64_t w[80];
  for (int i = 0; i < 16; i++) w[i] = be64(p + 8 * i);
  for (int i = 16; i < 80; i++) {
    uint64_t s0 = rotr64(w[i - 15], 1) ^ rotr64(w[i - 15], 8) ^ (w[i - 15] >> 7);
    uint64_t s1 = rotr64(w[i - 2], 19) ^ rotr64(w[i - 2], 61) ^ (w[i - 2] >> 6);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  uint64_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], k = h[7];
  for (int i = 0; i < 80; i++) {
    uint64_t t1 = k + (rotr64(e, 14) ^ rotr64(e, 18) ^ rotr64(e, 41)) + ((e & f) ^ (~e & g)) +
                  K512[i] + w[i];
    uint64_t t2 = (rotr64(a, 28) ^ rotr64(a, 34) ^ rotr64(a, 39)) + ((a & b) ^ (a & c) ^ (b & c));
    k = g;
    g = f;
    f = e;
    e = d + t1;
    d = c;
    c = b;
    b = a;
    a = t1 + t2;
  }
  h[0] += a;
  h[1] += b;
  h[2] += c;
  h[3] += d;
  h[4] += e;
  h[5] += f;
  h[6] += g;
  h[7] += k;
  secureZero(w, sizeof(w));
}

// ------------------------------------------------------------- RIPEMD-160 --

const uint8_t RL[80] = {0, 1, 2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14, 15,
                        7, 4, 13, 1,  10, 6,  15, 3,  12, 0,  9,  5,  2,  14, 11, 8,
                        3, 10, 14, 4, 9,  15, 8,  1,  2,  7,  0,  6,  13, 11, 5,  12,
                        1, 9, 11, 10, 0,  8,  12, 4,  13, 3,  7,  15, 14, 5,  6,  2,
                        4, 0, 5,  9,  7,  12, 2,  10, 14, 1,  3,  8,  11, 6,  15, 13};
const uint8_t RR[80] = {5,  14, 7,  0, 9,  2,  11, 4,  13, 6,  15, 8,  1,  10, 3,  12,
                        6,  11, 3,  7, 0,  13, 5,  10, 14, 15, 8,  12, 4,  9,  1,  2,
                        15, 5,  1,  3, 7,  14, 6,  9,  11, 8,  12, 2,  10, 0,  4,  13,
                        8,  6,  4,  1, 3,  11, 15, 0,  5,  12, 2,  13, 9,  7,  10, 14,
                        12, 15, 10, 4, 1,  5,  8,  7,  6,  2,  13, 14, 0,  3,  9,  11};
const uint8_t SL[80] = {11, 14, 15, 12, 5,  8,  7,  9,  11, 13, 14, 15, 6,  7,  9,  8,
                        7,  6,  8,  13, 11, 9,  7,  15, 7,  12, 15, 9,  11, 7,  13, 12,
                        11, 13, 6,  7,  14, 9,  13, 15, 14, 8,  13, 6,  5,  12, 7,  5,
                        11, 12, 14, 15, 14, 15, 9,  8,  9,  14, 5,  6,  8,  6,  5,  12,
                        9,  15, 5,  11, 6,  8,  13, 12, 5,  12, 13, 14, 11, 8,  5,  6};
const uint8_t SR[80] = {8,  9,  9,  11, 13, 15, 15, 5,  7,  7,  8,  11, 14, 14, 12, 6,
                        9,  13, 15, 7,  12, 8,  9,  11, 7,  7,  12, 7,  6,  15, 13, 11,
                        9,  7,  15, 11, 8,  6,  6,  14, 12, 13, 5,  14, 13, 13, 7,  5,
                        15, 5,  8,  11, 14, 14, 6,  14, 6,  9,  12, 9,  12, 5,  15, 8,
                        8,  5,  12, 9,  12, 5,  14, 6,  8,  13, 6,  5,  15, 13, 11, 11};
const uint32_t KL[5] = {0x00000000, 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xa953fd4e};
const uint32_t KR[5] = {0x50a28be6, 0x5c4dd124, 0x6d703ef3, 0x7a6d76e9, 0x00000000};

inline uint32_t rmdF(int round, uint32_t x, uint32_t y, uint32_t z) {
  switch (round) {
    case 0: return x ^ y ^ z;
    case 1: return (x & y) | (~x & z);
    case 2: return (x | ~y) ^ z;
    case 3: return (x & z) | (y & ~z);
    default: return x ^ (y | ~z);
  }
}

void ripemdBlock(uint32_t h[5], const uint8_t* p) {
  uint32_t x[16];
  for (int i = 0; i < 16; i++) x[i] = le32(p + 4 * i);
  uint32_t al = h[0], bl = h[1], cl = h[2], dl = h[3], el = h[4];
  uint32_t ar = h[0], br = h[1], cr = h[2], dr = h[3], er = h[4];
  for (int j = 0; j < 80; j++) {
    const int round = j / 16;
    uint32_t t = rotl32(al + rmdF(round, bl, cl, dl) + x[RL[j]] + KL[round], SL[j]) + el;
    al = el;
    el = dl;
    dl = rotl32(cl, 10);
    cl = bl;
    bl = t;
    t = rotl32(ar + rmdF(4 - round, br, cr, dr) + x[RR[j]] + KR[round], SR[j]) + er;
    ar = er;
    er = dr;
    dr = rotl32(cr, 10);
    cr = br;
    br = t;
  }
  uint32_t t = h[1] + cl + dr;
  h[1] = h[2] + dl + er;
  h[2] = h[3] + el + ar;
  h[3] = h[4] + al + br;
  h[4] = h[0] + bl + cr;
  h[0] = t;
}

// ------------------------------------------------------------ HMAC-SHA512 --

// The two hash states after absorbing the padded key, so PBKDF2 does not
// redo them on each of its 2048 rounds.
struct Hmac512 {
  Sha512 inner, outer;
  void init(const uint8_t* key, size_t keyLen) {
    uint8_t k[128] = {0};
    if (keyLen > 128) {
      sha512(key, keyLen, k);
    } else {
      memcpy(k, key, keyLen);
    }
    uint8_t pad[128];
    for (int i = 0; i < 128; i++) pad[i] = k[i] ^ 0x36;
    inner.init();
    inner.update(pad, 128);
    for (int i = 0; i < 128; i++) pad[i] = k[i] ^ 0x5c;
    outer.init();
    outer.update(pad, 128);
    secureZero(k, sizeof(k));
    secureZero(pad, sizeof(pad));
  }
  // MAC of msg; this object is left unchanged.
  void mac(const uint8_t* msg, size_t len, uint8_t out[64]) const {
    Sha512 s = inner;
    s.update(msg, len);
    uint8_t ih[64];
    s.final(ih);
    s = outer;
    s.update(ih, 64);
    s.final(out);
    secureZero(ih, sizeof(ih));
    secureZero(&s, sizeof(s));
  }
  void wipe() { secureZero(this, sizeof(*this)); }
};

// ----------------------------------------------------------------- BIP-32 --

const uint8_t ORDER_N[32] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                             0xff, 0xff, 0xff, 0xff, 0xfe, 0xba, 0xae, 0xdc, 0xe6, 0xaf, 0x48,
                             0xa0, 0x3b, 0xbf, 0xd2, 0x5e, 0x8c, 0xd0, 0x36, 0x41, 0x41};

// a >= b, big-endian.
bool geq(const uint8_t* a, const uint8_t* b) {
  for (int i = 0; i < 32; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return true;
}

bool isZero(const uint8_t* a) {
  uint8_t acc = 0;
  for (int i = 0; i < 32; i++) acc |= a[i];
  return acc == 0;
}

struct Node {
  uint8_t key[32];
  uint8_t chain[32];
  uint8_t pub[33];
};

bool compressedPub(Platform& p, const uint8_t priv[32], uint8_t out[33], uint8_t full[65]) {
  uint8_t u[65];
  if (!p.k1Public(priv, u) || u[0] != 0x04) return false;
  out[0] = static_cast<uint8_t>(0x02 | (u[64] & 1));
  memcpy(out + 1, u + 1, 32);
  if (full) memcpy(full, u, 65);
  return true;
}

uint32_t fingerprint(const uint8_t pub[33]) {
  uint8_t h[32], r[20];
  sha256(pub, 33, h);
  ripemd160(h, 32, r);
  return be32(r);
}

// CKDpriv (BIP-32): child `index` (>= 0x80000000 for hardened) of `parent`.
bool childKey(Platform& p, const Node& parent, uint32_t index, Node& child) {
  uint8_t data[37], i[64];
  if (index & 0x80000000u) {
    data[0] = 0;
    memcpy(data + 1, parent.key, 32);
  } else {
    memcpy(data, parent.pub, 33);
  }
  putBe32(data + 33, index);
  hmacSha512(parent.chain, 32, data, sizeof(data), i);
  bool ok = addModN(parent.key, i, child.key);
  memcpy(child.chain, i + 32, 32);
  ok = ok && compressedPub(p, child.key, child.pub, nullptr);
  secureZero(data, sizeof(data));
  secureZero(i, sizeof(i));
  return ok;
}

}  // namespace

// ---------------------------------------------------------- hash wrappers --

void Sha256::init() {
  static const uint32_t IV[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  memcpy(h, IV, sizeof(h));
  len = 0;
}

void Sha256::update(const uint8_t* data, size_t n) {
  size_t used = static_cast<size_t>(len % 64);
  len += n;
  while (n > 0) {
    size_t take = 64 - used < n ? 64 - used : n;
    memcpy(buf + used, data, take);
    used += take;
    data += take;
    n -= take;
    if (used == 64) {
      sha256Block(h, buf);
      used = 0;
    }
  }
}

void Sha256::final(uint8_t out[32]) {
  uint64_t bits = len * 8;
  uint8_t pad = 0x80;
  update(&pad, 1);
  pad = 0;
  while (len % 64 != 56) update(&pad, 1);
  uint8_t l[8];
  putBe64(l, bits);
  update(l, 8);
  for (int i = 0; i < 8; i++) putBe32(out + 4 * i, h[i]);
  secureZero(this, sizeof(*this));
}

void Sha512::init() {
  static const uint64_t IV[8] = {0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL,
                                 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
                                 0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL,
                                 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL};
  memcpy(h, IV, sizeof(h));
  len = 0;
}

void Sha512::update(const uint8_t* data, size_t n) {
  size_t used = static_cast<size_t>(len % 128);
  len += n;
  while (n > 0) {
    size_t take = 128 - used < n ? 128 - used : n;
    memcpy(buf + used, data, take);
    used += take;
    data += take;
    n -= take;
    if (used == 128) {
      sha512Block(h, buf);
      used = 0;
    }
  }
}

void Sha512::final(uint8_t out[64]) {
  uint64_t bits = len * 8;
  uint8_t pad = 0x80;
  update(&pad, 1);
  pad = 0;
  while (len % 128 != 112) update(&pad, 1);
  uint8_t l[16] = {0};
  putBe64(l + 8, bits);
  update(l, 16);
  for (int i = 0; i < 8; i++) putBe64(out + 8 * i, h[i]);
  secureZero(this, sizeof(*this));
}

void sha256(const uint8_t* msg, size_t len, uint8_t out[32]) {
  Sha256 s;
  s.init();
  s.update(msg, len);
  s.final(out);
}

void sha512(const uint8_t* msg, size_t len, uint8_t out[64]) {
  Sha512 s;
  s.init();
  s.update(msg, len);
  s.final(out);
}

void ripemd160(const uint8_t* msg, size_t len, uint8_t out[20]) {
  uint32_t h[5] = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0};
  uint8_t block[64];
  size_t off = 0;
  for (; len - off >= 64; off += 64) ripemdBlock(h, msg + off);
  size_t rest = len - off;
  memset(block, 0, sizeof(block));
  memcpy(block, msg + off, rest);
  block[rest] = 0x80;
  if (rest >= 56) {
    ripemdBlock(h, block);
    memset(block, 0, sizeof(block));
  }
  uint64_t bits = static_cast<uint64_t>(len) * 8;
  putLe32(block + 56, static_cast<uint32_t>(bits));
  putLe32(block + 60, static_cast<uint32_t>(bits >> 32));
  ripemdBlock(h, block);
  for (int i = 0; i < 5; i++) putLe32(out + 4 * i, h[i]);
}

void hmacSha512(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                uint8_t out[64]) {
  Hmac512 h;
  h.init(key, keyLen);
  h.mac(msg, msgLen, out);
  h.wipe();
}

void pbkdf2Sha512(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t out[64]) {
  Hmac512 h;
  h.init(pw, pwLen);
  // U1 = HMAC(pw, salt || INT(1))
  Sha512 s = h.inner;
  s.update(salt, saltLen);
  const uint8_t one[4] = {0, 0, 0, 1};
  s.update(one, 4);
  uint8_t u[64], ih[64];
  s.final(ih);
  s = h.outer;
  s.update(ih, 64);
  s.final(u);
  memcpy(out, u, 64);
  // U2..Uc: every message is the previous U (64 bytes), so each inner and
  // outer hash is exactly one block whose padding never changes. Build that
  // block once and run the compression on it directly: two per round, with
  // no buffering, byte-wise padding or state copies in between.
  uint8_t block[128];
  memset(block, 0, sizeof(block));
  memcpy(block, u, 64);
  block[64] = 0x80;
  putBe64(block + 120, (128 + 64) * 8);  // key block + message, in bits
  uint64_t st[8];
  for (uint32_t r = 1; r < iterations; r++) {
    memcpy(st, h.inner.h, sizeof(st));
    sha512Block(st, block);
    for (int i = 0; i < 8; i++) putBe64(block + 8 * i, st[i]);
    memcpy(st, h.outer.h, sizeof(st));
    sha512Block(st, block);
    for (int i = 0; i < 8; i++) putBe64(block + 8 * i, st[i]);
    for (int i = 0; i < 64; i++) out[i] ^= block[i];
  }
  secureZero(block, sizeof(block));
  secureZero(st, sizeof(st));
  secureZero(u, sizeof(u));
  secureZero(ih, sizeof(ih));
  h.wipe();
}

// ----------------------------------------------------------------- BIP-39 --

void bip39Word(uint16_t i, char out[9]) {
  memcpy(out, BIP39_WORDS + 8 * (i & 0x7ff), 8);
  out[8] = 0;
}

// The English list is in strcmp order: binary search, 11 comparisons.
int bip39Index(const char* word) {
  if (strlen(word) > 8) return -1;
  char w[9];
  int lo = 0, hi = 2047;
  while (lo <= hi) {
    const int mid = (lo + hi) / 2;
    bip39Word(static_cast<uint16_t>(mid), w);
    const int c = strcmp(word, w);
    if (c == 0) return mid;
    if (c < 0) {
      hi = mid - 1;
    } else {
      lo = mid + 1;
    }
  }
  return -1;
}

void bip39FromEntropy(const uint8_t entropy[16], uint16_t words[MNEMONIC_WORDS]) {
  uint8_t bits[17], h[32];
  memcpy(bits, entropy, 16);
  sha256(entropy, 16, h);
  bits[16] = h[0];  // only its top 4 bits are used
  for (size_t w = 0; w < MNEMONIC_WORDS; w++) {
    uint32_t v = 0;
    for (int b = 0; b < 11; b++) {
      size_t bit = w * 11 + b;
      v = (v << 1) | ((bits[bit / 8] >> (7 - bit % 8)) & 1);
    }
    words[w] = static_cast<uint16_t>(v);
  }
  secureZero(bits, sizeof(bits));
  secureZero(h, sizeof(h));
}

bool bip39Valid(const uint16_t words[MNEMONIC_WORDS]) {
  uint8_t bits[17] = {0};
  for (size_t w = 0; w < MNEMONIC_WORDS; w++) {
    for (int b = 0; b < 11; b++) {
      size_t bit = w * 11 + b;
      if ((words[w] >> (10 - b)) & 1) bits[bit / 8] |= static_cast<uint8_t>(0x80 >> (bit % 8));
    }
  }
  uint8_t h[32];
  sha256(bits, 16, h);
  bool ok = (h[0] & 0xf0) == (bits[16] & 0xf0);
  secureZero(bits, sizeof(bits));
  secureZero(h, sizeof(h));
  return ok;
}

size_t bip39Sentence(const uint16_t words[MNEMONIC_WORDS], char out[MNEMONIC_MAX]) {
  size_t n = 0;
  char w[9];
  for (size_t i = 0; i < MNEMONIC_WORDS; i++) {
    if (i > 0) out[n++] = ' ';
    bip39Word(words[i], w);
    size_t len = strlen(w);
    memcpy(out + n, w, len);
    n += len;
  }
  out[n] = 0;
  secureZero(w, sizeof(w));
  return n;
}

void bip39Seed(const uint16_t words[MNEMONIC_WORDS], uint8_t seed[SEED_LEN]) {
  char sentence[MNEMONIC_MAX];
  size_t len = bip39Sentence(words, sentence);
  static const char SALT[] = "mnemonic";  // + passphrase (none)
  pbkdf2Sha512(reinterpret_cast<const uint8_t*>(sentence), len,
               reinterpret_cast<const uint8_t*>(SALT), strlen(SALT), 2048, seed);
  secureZero(sentence, sizeof(sentence));
}

// ----------------------------------------------------------------- BIP-32 --

bool addModN(const uint8_t a[32], const uint8_t b[32], uint8_t out[32]) {
  if (geq(b, ORDER_N)) return false;
  uint8_t sum[32];
  unsigned carry = 0;
  for (int i = 31; i >= 0; i--) {
    unsigned v = static_cast<unsigned>(a[i]) + b[i] + carry;
    sum[i] = static_cast<uint8_t>(v);
    carry = v >> 8;
  }
  if (carry || geq(sum, ORDER_N)) {
    unsigned borrow = 0;
    for (int i = 31; i >= 0; i--) {
      int v = static_cast<int>(sum[i]) - ORDER_N[i] - static_cast<int>(borrow);
      borrow = v < 0 ? 1 : 0;
      sum[i] = static_cast<uint8_t>(v + (borrow ? 256 : 0));
    }
  }
  memcpy(out, sum, 32);
  secureZero(sum, sizeof(sum));
  return !isZero(out);
}

bool deriveEthAccount(Platform& p, const uint8_t seed[SEED_LEN], EthAccount& out) {
  static const char KEY[] = "Bitcoin seed";
  uint8_t i[64];
  hmacSha512(reinterpret_cast<const uint8_t*>(KEY), strlen(KEY), seed, SEED_LEN, i);
  Node a, b;
  memcpy(a.key, i, 32);
  memcpy(a.chain, i + 32, 32);
  secureZero(i, sizeof(i));
  bool ok = !isZero(a.key) && !geq(a.key, ORDER_N) && compressedPub(p, a.key, a.pub, nullptr);
  if (ok) out.masterFp = fingerprint(a.pub);
  // m/44'/60'/0'/0/0
  ok = ok && childKey(p, a, 0x8000002c, b);   // 44'
  ok = ok && childKey(p, b, 0x8000003c, a);   // 60'
  if (ok) out.parentFp = fingerprint(a.pub);
  ok = ok && childKey(p, a, 0x80000000, b);   // 0'  (the account MetaMask reads)
  if (ok) {
    memcpy(out.acctPub, b.pub, 33);
    memcpy(out.acctChain, b.chain, 32);
  }
  ok = ok && childKey(p, b, 0, a);            // 0
  ok = ok && childKey(p, a, 0, b);            // 0
  if (ok) {
    memcpy(out.priv, b.key, 32);
    uint8_t c[33];
    ok = compressedPub(p, out.priv, c, out.pub);
  }
  secureZero(&a, sizeof(a));
  secureZero(&b, sizeof(b));
  if (!ok) secureZero(&out, sizeof(out));
  return ok;
}

// ------------------------------------------------------------- self test --

bool hdSelfTest() {
  // Full digests, not prefixes: a fault late in a block (padding, the last
  // rounds, the length field) must fail here, not in the user's seed.
  static const uint8_t ABC[] = {'a', 'b', 'c'};
  static const uint8_t SHA256_ABC[32] = {
      0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
      0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad};
  static const uint8_t SHA512_ABC[64] = {
      0xdd, 0xaf, 0x35, 0xa1, 0x93, 0x61, 0x7a, 0xba, 0xcc, 0x41, 0x73, 0x49, 0xae, 0x20, 0x41, 0x31,
      0x12, 0xe6, 0xfa, 0x4e, 0x89, 0xa9, 0x7e, 0xa2, 0x0a, 0x9e, 0xee, 0xe6, 0x4b, 0x55, 0xd3, 0x9a,
      0x21, 0x92, 0x99, 0x2a, 0x27, 0x4f, 0xc1, 0xa8, 0x36, 0xba, 0x3c, 0x23, 0xa3, 0xfe, 0xeb, 0xbd,
      0x45, 0x4d, 0x44, 0x23, 0x64, 0x3c, 0xe8, 0x0e, 0x2a, 0x9a, 0xc9, 0x4f, 0xa5, 0x4c, 0xa4, 0x9f};
  // FIPS 180-2: the 112-byte message, two SHA-512 blocks.
  static const char TWO_BLOCKS[] =
      "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmn"
      "opqrsmnopqrstnopqrstu";
  static const uint8_t SHA512_TWO[64] = {
      0x8e, 0x95, 0x9b, 0x75, 0xda, 0xe3, 0x13, 0xda, 0x8c, 0xf4, 0xf7, 0x28, 0x14, 0xfc, 0x14, 0x3f,
      0x8f, 0x77, 0x79, 0xc6, 0xeb, 0x9f, 0x7f, 0xa1, 0x72, 0x99, 0xae, 0xad, 0xb6, 0x88, 0x90, 0x18,
      0x50, 0x1d, 0x28, 0x9e, 0x49, 0x00, 0xf7, 0xe4, 0x33, 0x1b, 0x99, 0xde, 0xc4, 0xb5, 0x43, 0x3a,
      0xc7, 0xd3, 0x29, 0xee, 0xb6, 0xdd, 0x26, 0x54, 0x5e, 0x96, 0xe5, 0x5b, 0x87, 0x4b, 0xe9, 0x09};
  static const uint8_t RMD_ABC[20] = {0x8e, 0xb2, 0x08, 0xf7, 0xe0, 0x5d, 0x98, 0x7a, 0x9b, 0x04,
                                      0x4a, 0x8e, 0x98, 0xc6, 0xb0, 0x87, 0xf1, 0x5a, 0x0b, 0xfc};
  // RFC 4231 test case 2: key "Jefe", data "what do ya want for nothing?"
  static const uint8_t HMAC512_TC2[64] = {
      0x16, 0x4b, 0x7a, 0x7b, 0xfc, 0xf8, 0x19, 0xe2, 0xe3, 0x95, 0xfb, 0xe7, 0x3b, 0x56, 0xe0, 0xa3,
      0x87, 0xbd, 0x64, 0x22, 0x2e, 0x83, 0x1f, 0xd6, 0x10, 0x27, 0x0c, 0xd7, 0xea, 0x25, 0x05, 0x54,
      0x97, 0x58, 0xbf, 0x75, 0xc0, 0x5a, 0x99, 0x4a, 0x6d, 0x03, 0x4f, 0x65, 0xf8, 0xf0, 0xe6, 0xfd,
      0xca, 0xea, 0xb1, 0xa3, 0x4d, 0x4a, 0x6b, 0x4b, 0x63, 0x6e, 0x07, 0x0a, 0x38, 0xbc, 0xe7, 0x37};
  // PBKDF2-HMAC-SHA512("password", "salt", 2 iterations, 64 bytes).
  static const uint8_t PBKDF2_2[64] = {
      0xe1, 0xd9, 0xc1, 0x6a, 0xa6, 0x81, 0x70, 0x8a, 0x45, 0xf5, 0xc7, 0xc4, 0xe2, 0x15, 0xce, 0xb6,
      0x6e, 0x01, 0x1a, 0x2e, 0x9f, 0x00, 0x40, 0x71, 0x3f, 0x18, 0xae, 0xfd, 0xb8, 0x66, 0xd5, 0x3c,
      0xf7, 0x6c, 0xab, 0x28, 0x68, 0xa3, 0x9b, 0x9f, 0x78, 0x40, 0xed, 0xce, 0x4f, 0xef, 0x5a, 0x82,
      0xbe, 0x67, 0x33, 0x5c, 0x77, 0xa6, 0x06, 0x8e, 0x04, 0x11, 0x27, 0x54, 0xf2, 0x7c, 0xcf, 0x4e};
  // BIP-32 test vector 1 (seed 000102..0f), chain m/0H: private key and chain code.
  static const uint8_t TV1_M0H_KEY[32] = {
      0xed, 0xb2, 0xe1, 0x4f, 0x9e, 0xe7, 0x7d, 0x26, 0xdd, 0x93, 0xb4, 0xec, 0xed, 0xe8, 0xd1, 0x6e,
      0xd4, 0x08, 0xce, 0x14, 0x9b, 0x6c, 0xd8, 0x0b, 0x07, 0x15, 0xa2, 0xd9, 0x11, 0xa0, 0xaf, 0xea};
  static const uint8_t TV1_M0H_CHAIN[32] = {
      0x47, 0xfd, 0xac, 0xbd, 0x0f, 0x10, 0x97, 0x04, 0x3b, 0x78, 0xc6, 0x3c, 0x20, 0xc3, 0x4e, 0xf4,
      0xed, 0x9a, 0x11, 0x1d, 0x98, 0x00, 0x47, 0xad, 0x16, 0x28, 0x2c, 0x7a, 0xe6, 0x23, 0x61, 0x41};

  uint8_t out[64];
  sha256(ABC, 3, out);
  bool ok = memcmp(out, SHA256_ABC, 32) == 0;
  sha512(ABC, 3, out);
  ok = ok && memcmp(out, SHA512_ABC, 64) == 0;
  sha512(reinterpret_cast<const uint8_t*>(TWO_BLOCKS), strlen(TWO_BLOCKS), out);
  ok = ok && strlen(TWO_BLOCKS) == 112 && memcmp(out, SHA512_TWO, 64) == 0;
  ripemd160(ABC, 3, out);
  ok = ok && memcmp(out, RMD_ABC, 20) == 0;
  static const char DATA[] = "what do ya want for nothing?";
  hmacSha512(reinterpret_cast<const uint8_t*>("Jefe"), 4, reinterpret_cast<const uint8_t*>(DATA),
             strlen(DATA), out);
  ok = ok && memcmp(out, HMAC512_TC2, 64) == 0;
  pbkdf2Sha512(reinterpret_cast<const uint8_t*>("password"), 8,
               reinterpret_cast<const uint8_t*>("salt"), 4, 2, out);
  ok = ok && memcmp(out, PBKDF2_2, 64) == 0;

  // BIP-32 master key and a hardened child, the same steps deriveEthAccount
  // takes for 44'/60'/0' (no curve operation needed).
  uint8_t seed[16], data[37], master[64], child[32];
  for (uint8_t i = 0; i < 16; i++) seed[i] = i;
  hmacSha512(reinterpret_cast<const uint8_t*>("Bitcoin seed"), 12, seed, sizeof(seed), master);
  data[0] = 0;
  memcpy(data + 1, master, 32);
  putBe32(data + 33, 0x80000000u);
  hmacSha512(master + 32, 32, data, sizeof(data), out);
  ok = ok && addModN(master, out, child) && memcmp(child, TV1_M0H_KEY, 32) == 0 &&
       memcmp(out + 32, TV1_M0H_CHAIN, 32) == 0;
  // a + b wraps around n: (n - 1) + 2 = 1; b >= n is an invalid child.
  uint8_t one[32] = {0}, two[32] = {0};
  two[31] = 2;
  one[31] = 1;
  uint8_t nm1[32];
  memcpy(nm1, ORDER_N, 32);
  nm1[31] -= 1;
  ok = ok && addModN(nm1, two, child) && memcmp(child, one, 32) == 0;
  ok = ok && !addModN(two, ORDER_N, child);
  secureZero(master, sizeof(master));
  secureZero(child, sizeof(child));
  secureZero(data, sizeof(data));

  // BIP-39: all-zero entropy is "abandon x11 about".
  uint8_t zero[16] = {0};
  uint16_t w[MNEMONIC_WORDS];
  bip39FromEntropy(zero, w);
  char word[9];
  bip39Word(w[11], word);
  ok = ok && w[0] == 0 && strcmp(word, "about") == 0 && bip39Valid(w);
  w[11] ^= 1;
  ok = ok && !bip39Valid(w);
  // The list is strictly in strcmp order (bip39Index relies on it), and
  // every word is found where it is.
  char prev[9];
  bip39Word(0, prev);
  for (uint16_t i = 1; ok && i < 2048; i++) {
    bip39Word(i, word);
    ok = strcmp(prev, word) < 0 && bip39Index(word) == i;
    memcpy(prev, word, sizeof(word));
  }
  ok = ok && bip39Index("abandon") == 0 && bip39Index("zoo") == 2047 &&
       bip39Index("cheese") >= 0 && bip39Index("abandonx") < 0 && bip39Index("") < 0 &&
       bip39Index("zzzzzzzzz") < 0;
  return ok;
}

}  // namespace ck
