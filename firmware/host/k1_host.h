// secp256k1 public key from a private key, for the PC build only (Windows
// CNG cannot derive it). Plain affine double-and-add: correct and simple,
// NOT constant-time - the ESP32 uses its PSA crypto library instead.
// Checked against the Dart BIP-32 implementation by test/device_seed_test.dart.
#pragma once

#include <stdint.h>
#include <string.h>

namespace k1host {

// 256-bit numbers as 8 little-endian 32-bit limbs.
struct U256 {
  uint32_t v[8];
};

const U256 P = {{0xFFFFFC2F, 0xFFFFFFFE, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF,
                 0xFFFFFFFF, 0xFFFFFFFF}};
const U256 GX = {{0x16F81798, 0x59F2815B, 0x2DCE28D9, 0x029BFCDB, 0xCE870B07, 0x55A06295,
                  0xF9DCBBAC, 0x79BE667E}};
const U256 GY = {{0xFB10D4B8, 0x9C47D08F, 0xA6855419, 0xFD17B448, 0x0E1108A8, 0x5DA4FBFC,
                  0x26A3C465, 0x483ADA77}};

inline bool geq(const U256& a, const U256& b) {
  for (int i = 7; i >= 0; i--) {
    if (a.v[i] != b.v[i]) return a.v[i] > b.v[i];
  }
  return true;
}

inline bool isZero(const U256& a) {
  for (uint32_t x : a.v) {
    if (x) return false;
  }
  return true;
}

// a - b, returns the borrow.
inline uint32_t subRaw(U256& r, const U256& a, const U256& b) {
  uint64_t borrow = 0;
  for (int i = 0; i < 8; i++) {
    uint64_t d = static_cast<uint64_t>(a.v[i]) - b.v[i] - borrow;
    r.v[i] = static_cast<uint32_t>(d);
    borrow = (d >> 63) & 1;
  }
  return static_cast<uint32_t>(borrow);
}

inline U256 add(const U256& a, const U256& b) {
  U256 r;
  uint64_t carry = 0;
  for (int i = 0; i < 8; i++) {
    uint64_t s = static_cast<uint64_t>(a.v[i]) + b.v[i] + carry;
    r.v[i] = static_cast<uint32_t>(s);
    carry = s >> 32;
  }
  if (carry || geq(r, P)) subRaw(r, r, P);
  return r;
}

inline U256 sub(const U256& a, const U256& b) {
  U256 r;
  if (subRaw(r, a, b)) {
    uint64_t carry = 0;
    for (int i = 0; i < 8; i++) {
      uint64_t s = static_cast<uint64_t>(r.v[i]) + P.v[i] + carry;
      r.v[i] = static_cast<uint32_t>(s);
      carry = s >> 32;
    }
  }
  return r;
}

// a * b mod p, using 2^256 = 2^32 + 977 (mod p).
inline U256 mul(const U256& a, const U256& b) {
  uint32_t t[16] = {0};
  for (int i = 0; i < 8; i++) {
    uint64_t carry = 0;
    for (int j = 0; j < 8; j++) {
      uint64_t x = static_cast<uint64_t>(a.v[i]) * b.v[j] + t[i + j] + carry;
      t[i + j] = static_cast<uint32_t>(x);
      carry = x >> 32;
    }
    t[i + 8] = static_cast<uint32_t>(carry);
  }
  // Fold the high half in twice: r = lo + hi * (2^32 + 977).
  uint32_t hi[9];
  memcpy(hi, t + 8, 32);
  hi[8] = 0;
  uint32_t lo[8];
  memcpy(lo, t, 32);
  for (int round = 0; round < 2; round++) {
    uint32_t s[10] = {0};
    uint64_t carry = 0;
    for (int i = 0; i < 10; i++) {
      uint64_t x = carry;
      if (i < 8) x += lo[i];
      if (i < 9) x += static_cast<uint64_t>(hi[i]) * 977;
      if (i >= 1 && i - 1 < 9) x += hi[i - 1];
      s[i] = static_cast<uint32_t>(x);
      carry = x >> 32;
    }
    memcpy(lo, s, 32);
    hi[0] = s[8];
    hi[1] = s[9];
    for (int i = 2; i < 9; i++) hi[i] = 0;
  }
  U256 r;
  memcpy(r.v, lo, 32);
  // What is left in hi is tiny: add it once more, then normalise.
  if (hi[0] || hi[1]) {
    U256 h = {{0}};
    uint64_t x = static_cast<uint64_t>(hi[0]) * 977;
    h.v[0] = static_cast<uint32_t>(x);
    x = (x >> 32) + hi[0] + static_cast<uint64_t>(hi[1]) * 977;
    h.v[1] = static_cast<uint32_t>(x);
    x = (x >> 32) + hi[1];
    h.v[2] = static_cast<uint32_t>(x);
    r = add(r, h);
  }
  while (geq(r, P)) subRaw(r, r, P);
  return r;
}

inline U256 inv(const U256& a) {  // a^(p-2)
  U256 e = P;
  e.v[0] -= 2;
  U256 r = {{1}};
  U256 b = a;
  for (int i = 0; i < 256; i++) {
    if ((e.v[i / 32] >> (i % 32)) & 1) r = mul(r, b);
    b = mul(b, b);
  }
  return r;
}

struct Pt {
  U256 x, y;
  bool inf;
};

inline Pt dbl(const Pt& p) {
  if (p.inf || isZero(p.y)) return {{{0}}, {{0}}, true};
  U256 three = {{3}}, two = {{2}};
  U256 l = mul(mul(three, mul(p.x, p.x)), inv(mul(two, p.y)));
  Pt r;
  r.inf = false;
  r.x = sub(sub(mul(l, l), p.x), p.x);
  r.y = sub(mul(l, sub(p.x, r.x)), p.y);
  return r;
}

inline Pt addPt(const Pt& p, const Pt& q) {
  if (p.inf) return q;
  if (q.inf) return p;
  if (memcmp(p.x.v, q.x.v, 32) == 0) {
    if (memcmp(p.y.v, q.y.v, 32) == 0) return dbl(p);
    return {{{0}}, {{0}}, true};
  }
  U256 l = mul(sub(q.y, p.y), inv(sub(q.x, p.x)));
  Pt r;
  r.inf = false;
  r.x = sub(sub(mul(l, l), p.x), q.x);
  r.y = sub(mul(l, sub(p.x, r.x)), p.y);
  return r;
}

inline U256 fromBe(const uint8_t b[32]) {
  U256 r;
  for (int i = 0; i < 8; i++) {
    const uint8_t* q = b + 28 - 4 * i;
    r.v[i] = (static_cast<uint32_t>(q[0]) << 24) | (static_cast<uint32_t>(q[1]) << 16) |
             (static_cast<uint32_t>(q[2]) << 8) | q[3];
  }
  return r;
}

inline void toBe(const U256& a, uint8_t b[32]) {
  for (int i = 0; i < 8; i++) {
    uint8_t* q = b + 28 - 4 * i;
    q[0] = static_cast<uint8_t>(a.v[i] >> 24);
    q[1] = static_cast<uint8_t>(a.v[i] >> 16);
    q[2] = static_cast<uint8_t>(a.v[i] >> 8);
    q[3] = static_cast<uint8_t>(a.v[i]);
  }
}

// pub = 04 || X || Y of priv * G. priv must be in [1, n-1].
inline bool publicKey(const uint8_t priv[32], uint8_t pub[65]) {
  U256 k = fromBe(priv);
  if (isZero(k)) return false;
  Pt r = {{{0}}, {{0}}, true};
  Pt g = {GX, GY, false};
  for (int i = 0; i < 256; i++) {
    if ((k.v[i / 32] >> (i % 32)) & 1) r = addPt(r, g);
    g = dbl(g);
  }
  if (r.inf) return false;
  pub[0] = 0x04;
  toBe(r.x, pub + 1);
  toBe(r.y, pub + 33);
  return true;
}

}  // namespace k1host
