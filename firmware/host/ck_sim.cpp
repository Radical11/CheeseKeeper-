// ck_sim: runs the CheeseKeeper device core (firmware/cheesekeeper/ck_core.cpp)
// on a PC, speaking the same newline-delimited JSON protocol over stdin/stdout
// that the ESP32 speaks over Bluetooth LE. The Flutter test-suite drives it to
// check the app against the real firmware logic without hardware.
//
// Usage: ck_sim [--state FILE] [--auto-button MS] [--no-button]
//               [--button-timeout MS] [--challenge-ttl MS] [--max-failures N]
//               [--fast-lockout]   (lockout delays divided by 10, for tests)
//               [--hold-ms MS]     (BOOT hold that overrides a lookalike warning)
//               [--cool-unit MS]   (length of one cooling-off "minute", for tests)
//               [--setup-timeout MS] (drop an unfinished on-device wallet)
//               [--display]        (act as if a screen is fitted, no recording)
//               [--radio]          (the phone is on the radio, not the cable)
//               [--derive HEX32]   (print the wallet of 16 bytes of entropy, exit)
//               [--screen-dir DIR] (act as if an OLED is fitted: every new
//                                   frame goes to DIR/screen-NNN.pbm, its
//                                   text to DIR/screens.txt)
//        ck_sim --render-samples DIR   (draw example screens and exit)
//
// Lines on stdin that start with '!' control the simulator instead:
//   !button      press and release the confirmation button
//   !press       press it and keep it down (a lookalike payment needs a hold)
//   !release     let it go
//   !refuse      say no on the device (the touch screen's NO button)
//   !hold        hold the button long enough for a factory reset
//   !disconnect  drop the "Bluetooth" connection (and reconnect)
//   !radio       the phone reconnects over the radio (pairing is refused)
//   !pick N      tap candidate N (0 = A) of the quiz on the touch screen
//   !back        swipe back one page of the recovery phrase
//   !cable       the phone reconnects over the USB cable (the default)
//   !screen      print {"screen":[...]}: the text the screen shows now
//   !reboot      power-cycle the device (state reloads from --state)
//   !quit        exit
#define _CRT_SECURE_NO_WARNINGS  // fopen for the screen images
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>

#include "ck_core.h"
#include "ck_hd.h"
#include "ck_tftui.h"
#include "k1_host.h"
#include "ck_ui.h"

#ifndef _WIN32
#error "ck_sim uses Windows CNG (bcrypt) for its crypto; build it on Windows"
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#pragma comment(lib, "bcrypt.lib")

#ifndef STATUS_AUTH_TAG_MISMATCH
#define STATUS_AUTH_TAG_MISMATCH ((NTSTATUS)0xC000A002L)
#endif

namespace {

using Clock = std::chrono::steady_clock;

class HostPlatform : public ck::Platform {
 public:
  explicit HostPlatform(std::string statePath) : statePath_(std::move(statePath)) { load(); }

  void reboot() { boot_ = Clock::now(); }

  // The phone's link: the USB cable unless --radio or !radio.
  bool wired = true;
  bool wiredLink() override { return wired; }

  void randomBytes(uint8_t* out, size_t len) override {
    BCryptGenRandom(nullptr, out, static_cast<ULONG>(len), BCRYPT_USE_SYSTEM_PREFERRED_RNG);
  }

  bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                  uint8_t out[32]) override {
    NTSTATUS st = BCryptHash(BCRYPT_HMAC_SHA256_ALG_HANDLE, const_cast<PUCHAR>(key),
                             static_cast<ULONG>(keyLen), const_cast<PUCHAR>(msg),
                             static_cast<ULONG>(msgLen), out, 32);
    return BCRYPT_SUCCESS(st);
  }

  // --- P-256 ECDH -----------------------------------------------------------
  bool p256Generate(uint8_t priv[32], uint8_t pub[65]) override {
    BCRYPT_KEY_HANDLE key = nullptr;
    uint8_t blob[sizeof(BCRYPT_ECCKEY_BLOB) + 96];
    ULONG cb = 0;
    bool ok = BCRYPT_SUCCESS(BCryptGenerateKeyPair(ecdhAlg(), &key, 256, 0)) &&
              BCRYPT_SUCCESS(BCryptFinalizeKeyPair(key, 0)) &&
              BCRYPT_SUCCESS(BCryptExportKey(key, nullptr, BCRYPT_ECCPRIVATE_BLOB, blob,
                                             sizeof(blob), &cb, 0)) &&
              cb == sizeof(blob);
    if (key) BCryptDestroyKey(key);
    if (!ok) return false;
    const uint8_t* xyd = blob + sizeof(BCRYPT_ECCKEY_BLOB);
    pub[0] = 0x04;
    memcpy(pub + 1, xyd, 64);
    memcpy(priv, xyd + 64, 32);
    ck::secureZero(blob, sizeof(blob));
    return true;
  }

  bool p256Ecdh(const uint8_t priv[32], const uint8_t ownPub[65], const uint8_t peerPub[65],
                uint8_t out[32]) override {
    if (ownPub[0] != 0x04 || peerPub[0] != 0x04) return false;
    BCRYPT_KEY_HANDLE mine = importEcc(ecdhAlg(), BCRYPT_ECDH_PRIVATE_P256_MAGIC, ownPub, priv);
    BCRYPT_KEY_HANDLE peer = importEcc(ecdhAlg(), BCRYPT_ECDH_PUBLIC_P256_MAGIC, peerPub, nullptr);
    BCRYPT_SECRET_HANDLE secret = nullptr;
    uint8_t raw[32];
    ULONG cb = 0;
    bool ok = mine && peer && BCRYPT_SUCCESS(BCryptSecretAgreement(mine, peer, &secret, 0)) &&
              BCRYPT_SUCCESS(BCryptDeriveKey(secret, BCRYPT_KDF_RAW_SECRET, nullptr, raw,
                                             sizeof(raw), &cb, 0)) &&
              cb == 32;
    if (secret) BCryptDestroySecret(secret);
    if (mine) BCryptDestroyKey(mine);
    if (peer) BCryptDestroyKey(peer);
    if (ok) {
      for (int i = 0; i < 32; i++) out[i] = raw[31 - i];  // CNG returns little-endian
    }
    ck::secureZero(raw, sizeof(raw));
    return ok;
  }

  // --- AES-256-GCM ------------------------------------------------------------
  bool aesGcm(bool encrypt, const uint8_t key[32], const uint8_t nonce[12], const uint8_t* aad,
              size_t aadLen, const uint8_t* in, size_t inLen, uint8_t* out) override {
    if (!encrypt && inLen < 16) return false;
    size_t dataLen = encrypt ? inLen : inLen - 16;
    BCRYPT_KEY_HANDLE k = nullptr;
    if (!BCRYPT_SUCCESS(BCryptGenerateSymmetricKey(aesAlg(), &k, nullptr, 0,
                                                    const_cast<PUCHAR>(key), 32, 0))) {
      return false;
    }
    uint8_t tag[16];
    if (!encrypt) memcpy(tag, in + dataLen, 16);
    BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
    BCRYPT_INIT_AUTH_MODE_INFO(info);
    info.pbNonce = const_cast<PUCHAR>(nonce);
    info.cbNonce = 12;
    info.pbAuthData = const_cast<PUCHAR>(aad);
    info.cbAuthData = static_cast<ULONG>(aadLen);
    info.pbTag = tag;
    info.cbTag = 16;
    ULONG cb = 0;
    NTSTATUS st;
    if (encrypt) {
      st = BCryptEncrypt(k, const_cast<PUCHAR>(in), static_cast<ULONG>(dataLen), &info, nullptr, 0,
                         out, static_cast<ULONG>(dataLen), &cb, 0);
      if (BCRYPT_SUCCESS(st)) memcpy(out + dataLen, tag, 16);
    } else {
      st = BCryptDecrypt(k, const_cast<PUCHAR>(in), static_cast<ULONG>(dataLen), &info, nullptr, 0,
                         out, static_cast<ULONG>(dataLen), &cb, 0);
    }
    BCryptDestroyKey(k);
    return BCRYPT_SUCCESS(st) && cb == dataLen;
  }

  // --- secp256k1 ECDSA (Ethereum) --------------------------------------------
  bool k1Check(const uint8_t priv[32], const uint8_t pub[65]) override {
    // Sign a random hash with d and verify it with (X, Y): only succeeds if
    // the public key really belongs to the private key.
    uint8_t hash[32], sig[64];
    randomBytes(hash, sizeof(hash));
    if (!k1Sign(priv, pub, hash, sig)) return false;
    BCRYPT_KEY_HANDLE pk = importEcc(k1Alg(), BCRYPT_ECDSA_PUBLIC_GENERIC_MAGIC, pub, nullptr);
    if (!pk) return false;
    NTSTATUS st = BCryptVerifySignature(pk, nullptr, hash, 32, sig, 64, 0);
    BCryptDestroyKey(pk);
    return BCRYPT_SUCCESS(st);
  }

  bool k1Sign(const uint8_t priv[32], const uint8_t pub[65], const uint8_t hash[32],
              uint8_t sig[64]) override {
    if (pub[0] != 0x04) return false;
    BCRYPT_KEY_HANDLE k = importEcc(k1Alg(), BCRYPT_ECDSA_PRIVATE_GENERIC_MAGIC, pub, priv);
    if (!k) return false;
    ULONG cb = 0;
    NTSTATUS st = BCryptSignHash(k, nullptr, const_cast<PUCHAR>(hash), 32, sig, 64, &cb, 0);
    BCryptDestroyKey(k);
    return BCRYPT_SUCCESS(st) && cb == 64;
  }

  bool k1Public(const uint8_t priv[32], uint8_t pub[65]) override {
    return k1host::publicKey(priv, pub);
  }

  uint32_t nowMs() override {
    return static_cast<uint32_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - boot_).count());
  }

  bool storeLoad(const char* key, uint8_t* out, size_t len) override {
    auto it = store_.find(key);
    if (it == store_.end() || it->second.size() != len * 2) return false;
    return ck::hexDecode(it->second.c_str(), out, len);
  }

  bool storeSave(const char* key, const uint8_t* data, size_t len) override {
    std::string hex(len * 2 + 1, '\0');
    ck::hexEncode(data, len, &hex[0]);
    hex.resize(len * 2);
    store_[key] = hex;
    return save();
  }

  bool storeErase() override {
    store_.clear();
    return save();
  }

  void showTransaction(const char* text) override {
    fprintf(stderr, "ck_sim: SIGN REQUEST: %s\n", text);
  }

  void sendLine(const char* line) override {
    std::lock_guard<std::mutex> lock(outMutex_);
    fputs(line, stdout);
    fputc('\n', stdout);
    fflush(stdout);
  }

 private:
  static BCRYPT_ALG_HANDLE open(LPCWSTR id) {
    BCRYPT_ALG_HANDLE h = nullptr;
    if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(&h, id, nullptr, 0))) return nullptr;
    return h;
  }
  static BCRYPT_ALG_HANDLE ecdhAlg() {
    static BCRYPT_ALG_HANDLE h = open(BCRYPT_ECDH_P256_ALGORITHM);
    return h;
  }
  static BCRYPT_ALG_HANDLE aesAlg() {
    static BCRYPT_ALG_HANDLE h = [] {
      BCRYPT_ALG_HANDLE a = open(BCRYPT_AES_ALGORITHM);
      if (a) {
        BCryptSetProperty(a, BCRYPT_CHAINING_MODE, (PUCHAR)BCRYPT_CHAIN_MODE_GCM,
                          sizeof(BCRYPT_CHAIN_MODE_GCM), 0);
      }
      return a;
    }();
    return h;
  }
  static BCRYPT_ALG_HANDLE k1Alg() {
    static BCRYPT_ALG_HANDLE h = [] {
      BCRYPT_ALG_HANDLE a = open(BCRYPT_ECDSA_ALGORITHM);
      if (a && !BCRYPT_SUCCESS(BCryptSetProperty(a, BCRYPT_ECC_CURVE_NAME,
                                                 (PUCHAR)BCRYPT_ECC_CURVE_SECP256K1,
                                                 sizeof(BCRYPT_ECC_CURVE_SECP256K1), 0))) {
        fprintf(stderr, "ck_sim: this Windows has no secp256k1 support\n");
      }
      return a;
    }();
    return h;
  }
  // Imports a 256-bit EC key from an uncompressed point (+ optional scalar).
  static BCRYPT_KEY_HANDLE importEcc(BCRYPT_ALG_HANDLE alg, ULONG magic, const uint8_t pub[65],
                                     const uint8_t* priv) {
    uint8_t blob[sizeof(BCRYPT_ECCKEY_BLOB) + 96];
    auto* hdr = reinterpret_cast<BCRYPT_ECCKEY_BLOB*>(blob);
    hdr->dwMagic = magic;
    hdr->cbKey = 32;
    memcpy(blob + sizeof(BCRYPT_ECCKEY_BLOB), pub + 1, 64);
    ULONG len = sizeof(BCRYPT_ECCKEY_BLOB) + 64;
    if (priv) {
      memcpy(blob + len, priv, 32);
      len += 32;
    }
    BCRYPT_KEY_HANDLE k = nullptr;
    NTSTATUS st = BCryptImportKeyPair(alg, nullptr, priv ? BCRYPT_ECCPRIVATE_BLOB : BCRYPT_ECCPUBLIC_BLOB,
                                      &k, blob, len, 0);
    ck::secureZero(blob, sizeof(blob));
    return BCRYPT_SUCCESS(st) ? k : nullptr;
  }

  void load() {
    if (statePath_.empty()) return;
    std::ifstream in(statePath_);
    std::string line;
    while (std::getline(in, line)) {
      size_t eq = line.find('=');
      if (eq != std::string::npos) store_[line.substr(0, eq)] = line.substr(eq + 1);
    }
  }

  bool save() {
    if (statePath_.empty()) return true;
    std::ofstream out(statePath_, std::ios::trunc);
    for (const auto& kv : store_) out << kv.first << '=' << kv.second << '\n';
    return static_cast<bool>(out);
  }

  std::string statePath_;
  std::map<std::string, std::string> store_;
  Clock::time_point boot_ = Clock::now();
  std::mutex outMutex_;
};

struct Options {
  std::string statePath;
  long autoButtonMs = -1;
  ck::Config config;
  std::string screenDir;
  std::string samplesDir;
  bool display = false;      // act as if a screen is fitted (no recording)
  bool radio = false;        // the phone starts on the radio, not the cable
  std::string deriveHex;     // --derive: print the wallet of this entropy and exit
};

// ------------------------------------------------------------------ screen --

// Fingerprint as the app and the ESP32 show it: SHA-256 of the identity key,
// first 8 bytes, in groups of four hex digits.
std::string fingerprintOf(const uint8_t* pub) {
  uint8_t h[32] = {0};
  BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0, const_cast<PUCHAR>(pub),
             static_cast<ULONG>(ck::PUB_LEN), h, 32);
  char out[24];
  snprintf(out, sizeof(out), "%02X%02X-%02X%02X-%02X%02X-%02X%02X", h[0], h[1], h[2], h[3], h[4],
           h[5], h[6], h[7]);
  return out;
}

// Binary PBM (P4): 1 = lit pixel.
bool writePbm(const std::string& path, const ck::Canvas& c) {
  FILE* f = fopen(path.c_str(), "wb");
  if (!f) return false;
  fprintf(f, "P4\n%d %d\n", ck::SCREEN_W, ck::SCREEN_H);
  for (int y = 0; y < ck::SCREEN_H; y++) {
    uint8_t row[ck::SCREEN_W / 8] = {0};
    for (int x = 0; x < ck::SCREEN_W; x++) {
      if (c.pixel(x, y)) row[x >> 3] |= static_cast<uint8_t>(0x80 >> (x & 7));
    }
    fwrite(row, 1, sizeof(row), f);
  }
  fclose(f);
  return true;
}

// Binary PPM (P6): what the colour TFT shows for this frame (ck_tftui.h).
bool writeTftPpm(const std::string& path, const ck::Canvas& c, const ck::Chrome& ch, int lift = 0,
                 const float* look = nullptr) {
  static uint16_t px[ck::TFT_W * ck::TFT_H];
  float lx, ly;
  ck::defaultLook(ch.mood, lx, ly);
  if (look != nullptr) lx = look[0], ly = look[1];
  ck::composeTft(c, ch, lx, ly, 0, lift, px);
  FILE* f = fopen(path.c_str(), "wb");
  if (!f) return false;
  fprintf(f, "P6\n%d %d\n255\n", ck::TFT_W, ck::TFT_H);
  for (uint16_t v : px) {
    uint8_t rgb[3] = {static_cast<uint8_t>((v >> 8) & 0xF8), static_cast<uint8_t>((v >> 3) & 0xFC),
                      static_cast<uint8_t>((v << 3) & 0xF8)};
    fwrite(rgb, 1, 3, f);
  }
  fclose(f);
  return true;
}

void appendText(const std::string& dir, const std::string& name, const ck::Canvas& c) {
  FILE* f = fopen((dir + "/screens.txt").c_str(), "ab");
  if (!f) return;
  fprintf(f, "== %s\n", name.c_str());
  for (int i = 0; i < c.lines; i++) fprintf(f, "%s\n", c.text[i]);
  fclose(f);
}

std::string jsonString(const char* s) {
  std::string o = "\"";
  for (; *s; s++) {
    if (*s == '"' || *s == '\\') o += '\\';
    o += *s;
  }
  return o + "\"";
}

// {"screen":["line", ...]}: what the screen shows now (tests only; the
// ESP32 has no such command).
std::string screenJson(const ck::Device& d) {
  std::string fp = fingerprintOf(d.identityPub());
  ck::UiExtras ex;
  ex.fingerprint = fp.c_str();
  auto c = std::make_unique<ck::Canvas>();
  ck::renderScreen(d.status(), ex, *c);
  std::string o = "{\"screen\":[";
  for (int i = 0; i < c->lines; i++) {
    if (i) o += ",";
    o += jsonString(c->text[i]);
  }
  return o + "]}";
}

// --derive HEX: the phrase, wallet key and account key the device makes
// from 16 bytes of entropy, for the differential test against the app's
// BIP-39/BIP-32 code.
int deriveMode(HostPlatform& p, const std::string& hex) {
  uint8_t ent[16];
  if (hex.size() != 32 || !ck::hexDecode(hex.c_str(), ent, sizeof(ent))) return 2;
  uint16_t words[ck::MNEMONIC_WORDS];
  ck::bip39FromEntropy(ent, words);
  char sentence[ck::MNEMONIC_MAX];
  ck::bip39Sentence(words, sentence);
  uint8_t seed[ck::SEED_LEN];
  ck::bip39Seed(words, seed);
  ck::EthAccount a;
  if (!ck::deriveEthAccount(p, seed, a)) return 1;
  char priv[65], pub[131], acct[67], cc[65], seedHex[129];
  ck::hexEncode(a.priv, 32, priv);
  ck::hexEncode(a.pub, 65, pub);
  ck::hexEncode(a.acctPub, 33, acct);
  ck::hexEncode(a.acctChain, 32, cc);
  ck::hexEncode(seed, 64, seedHex);
  printf("{\"words\":\"%s\",\"seed\":\"%s\",\"priv\":\"%s\",\"pub\":\"%s\",\"acct\":\"%s\","
         "\"cc\":\"%s\",\"pfp\":%lu,\"mfp\":%lu,\"valid\":%s,\"selftest\":%s}\n",
         sentence, seedHex, priv, pub, acct, cc, static_cast<unsigned long>(a.parentFp),
         static_cast<unsigned long>(a.masterFp), ck::bip39Valid(words) ? "true" : "false",
         ck::hdSelfTest() ? "true" : "false");
  return 0;
}

// Records every distinct frame the device would put on its screen.
class ScreenRecorder {
 public:
  explicit ScreenRecorder(std::string dir) : dir_(std::move(dir)) {}
  void update(const ck::Device& d, uint32_t resetHoldLeft = 0) {
    std::string fp = fingerprintOf(d.identityPub());
    ck::UiExtras ex;
    ex.fingerprint = fp.c_str();
    ex.name = "CheeseKeeper-SIM0";
    ex.resetHoldMsLeft = resetHoldLeft;
    auto c = std::make_unique<ck::Canvas>();
    ck::renderScreen(d.status(), ex, *c);
    if (last_ && *c == *last_) return;
    char name[32];
    snprintf(name, sizeof(name), "screen-%03u.pbm", count_++);
    writePbm(dir_ + "/" + name, *c);
    appendText(dir_, name, *c);
    last_ = std::move(c);
  }

 private:
  std::string dir_;
  std::unique_ptr<ck::Canvas> last_;
  unsigned count_ = 0;
};

// u256 (big-endian) from a decimal string.
void setU256(const char* dec, uint8_t out[32]) {
  memset(out, 0, 32);
  for (; *dec; dec++) {
    unsigned carry = static_cast<unsigned>(*dec - '0');
    for (int i = 31; i >= 0; i--) {
      unsigned v = out[i] * 10u + carry;
      out[i] = static_cast<uint8_t>(v & 0xff);
      carry = v >> 8;
    }
  }
}

void setAddress(const char* hex40, uint8_t out[20]) { ck::hexDecode(hex40, out, 20); }

// Draws the screens a user can meet, for review and for the docs, and checks
// the fee rounding. Returns the process exit code.
int renderSamples(const std::string& dir) {
  int failures = 0;
  struct Case {
    const char* in;
    size_t max;
    const char* out;  // nullptr: must not fit
  };
  const Case cases[] = {
      {"0.000441000000021", 17, "0.000441000000021"},
      {"0.000441000000021", 9, "0.0004411"},
      {"0.00042", 9, "0.00042"},
      {"9.9999", 3, "10"},
      {"0.99999", 3, "1"},
      {"1.25", 3, "1.3"},
      {"1.2000001", 4, "1.21"},
      {"0.0000000001", 9, "0.0000001"},
      {"123456", 3, nullptr},
      {"123456.5", 5, nullptr},
  };
  for (const Case& t : cases) {
    char buf[96];
    snprintf(buf, sizeof(buf), "%s", t.in);
    bool ok = ck::roundUpDecimal(buf, t.max);
    bool pass = t.out ? (ok && strcmp(buf, t.out) == 0) : !ok;
    if (!pass) {
      fprintf(stderr, "roundUpDecimal(%s, %u) gave %s (%s)\n", t.in, (unsigned)t.max, buf,
              ok ? "fits" : "no fit");
      failures++;
    }
  }

  const char* fp = "3F9A-07C2-B14E-8D55";
  ck::UiExtras ex;
  ex.fingerprint = fp;
  ex.name = "CheeseKeeper-1A2B";
  auto c = std::make_unique<ck::Canvas>();
  auto shot = [&](const char* name, const ck::Status& st, const ck::UiExtras& e) {
    ck::renderScreen(st, e, *c);
    writePbm(dir + "/" + name + ".pbm", *c);
    appendText(dir, name, *c);
    // The colour screen with a touch panel (tft/) and without (tft-boot/).
    CreateDirectoryA((dir + "/tft").c_str(), nullptr);
    CreateDirectoryA((dir + "/tft-boot").c_str(), nullptr);
    writeTftPpm(dir + "/tft-boot/" + name + ".ppm", *c, ck::chromeFor(st, e, false));
    ck::UiExtras touch = e;
    touch.touch = true;
    ck::renderScreen(st, touch, *c);
    writeTftPpm(dir + "/tft/" + name + ".ppm", *c, ck::chromeFor(st, touch, true));
  };
  // Moments only the touch screen has, drawn with their own decorations.
  auto touchShot = [&](const char* name, const ck::Status& st, ck::Chrome ch, int lift,
                       const float* look = nullptr) {
    ck::UiExtras touch = ex;
    touch.touch = true;
    ck::renderScreen(st, touch, *c);
    writeTftPpm(dir + "/tft/" + name + ".ppm", *c, ch, lift, look);
  };

  // A signing log head as it might look after a few payments.
  static const uint8_t head[32] = {0x9f, 0x2c, 0x1a, 0x3b, 0x55, 0x01, 0x02, 0x03};

  ck::Status idle;
  idle.maxFailures = 10;
  shot("01-not-set-up", idle, ex);
  idle.provisioned = true;
  idle.connected = true;
  idle.session = true;
  idle.logCount = 37;
  idle.logHead = head;
  shot("02-ready", idle, ex);

  ck::Status pair;
  pair.connected = pair.session = true;
  pair.prompt = ck::Prompt::Pair;
  pair.promptMsLeft = 27400;
  shot("03-pair", pair, ex);

  // 0.05 ETH on Sepolia, EIP-1559, to an address this device never paid.
  ck::TxSummary eth;
  eth.type = 2;
  eth.chainId = 11155111;
  eth.nonce = 7;
  eth.gasLimit = 21000;
  setAddress("5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", eth.to);
  memcpy(eth.recipient, eth.to, 20);
  setU256("50000000000000000", eth.amount);
  setU256("441000000021000", eth.maxFee);
  ck::Status sign;
  sign.provisioned = sign.connected = sign.session = true;
  sign.prompt = ck::Prompt::Sign;
  sign.tx = &eth;
  sign.payee = ck::Payee::New;
  sign.promptMsLeft = 28200;
  sign.promptElapsedMs = 1800;
  shot("04-sign-new-payee", sign, ex);
  sign.promptMsLeft = 24100;
  sign.promptElapsedMs = 5900;
  shot("05-sign-new-payee-2", sign, ex);
  sign.promptMsLeft = 20100;
  sign.promptElapsedMs = 9900;
  shot("06-sign-new-payee-3", sign, ex);

  // 1,250.5 USDC on mainnet to someone paid before.
  ck::TxSummary usdc = eth;
  usdc.chainId = 1;
  usdc.token = true;
  setAddress("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48", usdc.to);
  setAddress("fb6916095ca1df60bb79ce92ce3ea74c37c5d359", usdc.recipient);
  setU256("1250500000", usdc.amount);
  setU256("2100000000000000", usdc.maxFee);
  sign.tx = &usdc;
  sign.payee = ck::Payee::Known;
  sign.promptMsLeft = 29000;
  sign.promptElapsedMs = 1000;
  shot("07-sign-known-payee", sign, ex);
  sign.promptElapsedMs = 4500;
  shot("08-sign-known-payee-2", sign, ex);

  // A token the device does not know, on a chain it does not know.
  ck::TxSummary odd = usdc;
  odd.chainId = 137;
  setAddress("2791bca1f2de4661ed88a30c99a7a9449aa84174", odd.to);
  setU256("1000000000000000000000000", odd.amount);
  sign.tx = &odd;
  sign.promptElapsedMs = 1000;
  shot("09-sign-unknown-token", sign, ex);

  // Address poisoning: same first and last characters as a payee paid before.
  ck::TxSummary poison = eth;
  uint8_t known[20];
  setAddress("5aae0c51d4f6a4e8b3a7c9e1f2d3b4a5c61beaed", poison.recipient);
  setAddress("5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", known);
  if (ck::lookalikeScore(poison.recipient, known) == 0) {
    fprintf(stderr, "lookalikeScore missed the sample poisoned address\n");
    failures++;
  }
  ck::Status look = sign;
  look.tx = &poison;
  look.payee = ck::Payee::Lookalike;
  look.like = known;
  look.holdMs = 5000;
  look.promptMsLeft = 28000;
  look.promptElapsedMs = 1000;
  shot("10-lookalike", look, ex);
  look.promptElapsedMs = 5000;
  shot("11-lookalike-compare", look, ex);
  look.promptElapsedMs = 9000;
  shot("12-lookalike-amount", look, ex);
  look.holdMsLeft = 2400;
  shot("13-lookalike-hold", look, ex);

  ck::Status erase;
  erase.provisioned = erase.connected = erase.session = true;
  erase.prompt = ck::Prompt::Erase;
  erase.promptMsLeft = 19000;
  shot("14-erase", erase, ex);

  ck::Status policy = erase;
  policy.prompt = ck::Prompt::Policy;
  policy.policyFrom = 0;
  policy.policyTo = 60;
  shot("15-cooling-on", policy, ex);

  ck::Status notice = idle;
  notice.notice = "signed";
  shot("16-signed", notice, ex);
  notice.notice = "cooling_started";
  notice.coolMinutes = 60;
  notice.coolMsLeft = 3600000;
  shot("17-cooling-started", notice, ex);
  notice.notice = "unsupported_tx";
  shot("18-refused", notice, ex);
  notice.notice = "bad_proof";
  notice.failures = 3;
  shot("19-wrong-password", notice, ex);
  notice.notice = "button_timeout";
  shot("20-timed-out", notice, ex);

  ck::Status cooling = idle;
  cooling.coolMinutes = 60;
  cooling.coolMsLeft = 41 * 60000 + 5000;
  shot("21-ready-cooling", cooling, ex);

  ck::Status locked = idle;
  locked.failures = 5;
  locked.lockedMs = 299000;
  shot("22-locked", locked, ex);

  ck::UiExtras hold = ex;
  hold.resetHoldMsLeft = 6200;
  shot("23-reset-hold", idle, hold);

  ck::Status fault;
  fault.faulted = true;
  shot("24-fault", fault, ex);

  // A wallet created on the device: the phrase, then the quiz. (The BIP-39
  // test phrase "abandon ... about", never a real one.)
  uint8_t zeroEntropy[16] = {0};
  uint16_t words[ck::MNEMONIC_WORDS];
  ck::bip39FromEntropy(zeroEntropy, words);
  ck::Status backup;
  backup.connected = backup.session = true;
  backup.prompt = ck::Prompt::Backup;
  backup.words = words;
  shot("25-backup-words", backup, ex);
  backup.backupPage = 3;
  shot("26-backup-words-4", backup, ex);
  ck::Status check = backup;
  check.prompt = ck::Prompt::Check;
  check.checkNum = 1;
  check.checkPos = 12;
  static const uint16_t choices[3] = {1300, 3, 77};
  check.choices = choices;
  shot("27-backup-check", check, ex);
  check.checkNum = 3;
  check.choices = nullptr;
  shot("28-backup-checked", check, ex);
  ck::Status wrong = backup;
  wrong.backupPage = 0;
  wrong.notice = "wrong_word";
  shot("29-backup-wrong", wrong, ex);

  // A fee far above normal (0.0525 ETH for a plain transfer): held, like a lookalike.
  ck::TxSummary dear = eth;
  setU256("52500000000000000", dear.maxFee);
  ck::Status fee = sign;
  fee.tx = &dear;
  fee.payee = ck::Payee::Known;
  fee.highFee = true;
  fee.holdMs = 5000;
  fee.promptMsLeft = 28000;
  fee.promptElapsedMs = 1000;
  shot("30-high-fee", fee, ex);
  fee.holdMsLeft = 3100;
  shot("31-high-fee-hold", fee, ex);

  // `show`: the receive address, to compare with the app.
  ck::Status show = idle;
  uint8_t mine[20];
  setAddress("9858effd232b4033e47d90003d41ec34ecaeda94", mine);
  show.prompt = ck::Prompt::Address;
  show.address = mine;
  show.promptMsLeft = 54000;
  shot("32-receive-address", show, ex);

  {
    ck::UiExtras touch = ex;
    touch.touch = true;
    ck::Status home = idle;
    home.notice = nullptr;
    ck::Chrome poke = ck::chromeFor(home, touch, true);
    poke.right = ck::Side::Bubble;
    poke.bubble = 1;
    poke.mood = ck::Mood::Happy;
    touchShot("40-poked", home, poke, 5);
    ck::Status yay = idle;
    yay.notice = "signed";
    yay.noticeAgeMs = 300;
    ck::Chrome party = ck::chromeFor(yay, touch, true);
    party.fx = 9;
    touchShot("41-signed-confetti", yay, party, 6);
    ck::Status push = sign;
    push.tx = &eth;
    push.payee = ck::Payee::New;
    ck::Chrome pushed = ck::chromeFor(push, touch, true);
    pushed.pressed = 1;
    touchShot("42-sign-ok-pushed", push, pushed, 0);
    ck::Chrome holding = ck::chromeFor(fee, touch, true);
    holding.pressed = 1;
    touchShot("43-high-fee-holding", fee, holding, 0);
    // Touch play: tickled (three quick pokes), stroked, eyes on a finger
    // at the bottom left.
    ck::Chrome tickled = ck::chromeFor(home, touch, true);
    tickled.right = ck::Side::Bubble;
    tickled.bubble = 4;
    tickled.mood = ck::Mood::Laugh;
    touchShot("44-tickled", home, tickled, 4);
    ck::Chrome purr = ck::chromeFor(home, touch, true);
    purr.right = ck::Side::Hearts;
    purr.frame = 20;
    purr.mood = ck::Mood::Purr;
    touchShot("45-stroked", home, purr, 0);
    ck::Status calm = idle;
    calm.notice = nullptr;
    calm.connected = true;
    float look[2];
    ck::keeperLookAt(30, ck::TFT_H - 20, 0, look[0], look[1]);
    touchShot("46-looks-at-finger", calm, ck::chromeFor(calm, touch, true), 0, look);
    // A hug (a finger held still on it), and a crumb to feed it.
    ck::Chrome hug = ck::chromeFor(home, touch, true);
    hug.left = ck::Side::Hearts;
    hug.right = ck::Side::Bubble;
    hug.bubble = ck::BUBBLE_HUG;
    hug.frame = 30;
    hug.mood = ck::Mood::Purr;
    touchShot("47-hugged", home, hug, 0);
    ck::Chrome snack = ck::chromeFor(calm, touch, true);
    snack.left = ck::Side::Snack;
    snack.frame = 10;
    const float atSnack[2] = {-0.85f, 0.25f};
    touchShot("48-snack", calm, snack, 0, atSnack);
    ck::Chrome nom = ck::chromeFor(home, touch, true);
    nom.right = ck::Side::Bubble;
    nom.bubble = ck::BUBBLE_NOM;
    nom.mood = ck::Mood::Happy;
    touchShot("49-nom", home, nom, 12);
  }

  // Touch play rules: a stroke is two turns of STROKE_MIN_PX or more; three
  // pokes in quick succession tickle; the eyes turn towards the finger.
  {
    auto expect = [&](bool ok, const char* what) {
      if (!ok) {
        fprintf(stderr, "touch play: %s\n", what);
        failures++;
      }
    };
    ck::StrokeDetector sd;
    sd.start(100);
    bool petted = false;
    for (int x : {110, 120, 110, 100}) petted = sd.move(x);
    expect(!petted, "one turn is not a stroke");
    for (int x : {110, 120}) petted = sd.move(x);
    expect(petted, "two turns are a stroke");
    sd.start(100);
    petted = false;
    for (int x : {103, 100, 103, 100, 103, 100, 103}) petted = petted || sd.move(x);
    expect(!petted, "a trembling finger is not a stroke");
    ck::PokeCounter pc;
    const bool p1 = pc.poke(1000), p2 = pc.poke(1500), p3 = pc.poke(2000);
    expect(!p1 && !p2 && p3, "three quick pokes tickle");
    const bool s1 = pc.poke(10000), s2 = pc.poke(11500), s3 = pc.poke(13000);
    expect(!s1 && !s2 && !s3, "slow pokes do not tickle");
    float lx, ly;
    ck::keeperLookAt(0, ck::TFT_H - 1, 0, lx, ly);
    expect(lx < -0.5f && ly > 0.5f, "a finger at the bottom left: looks down and left");
    ck::keeperLookAt(ck::TFT_W - 1, 0, 0, lx, ly);
    expect(lx > 0.5f && ly < 0, "a finger at the top right: looks up and right");
    expect(lx * lx + ly * ly <= 1.0001f, "the look stays inside the eye");
    // The quiz on the panel: one candidate per big line (the panel starts
    // at FRAME_Y; lines at rows 12, 27, 42 of the 128x64 screen, 14 tall).
    const int cx = ck::TFT_W / 2;
    expect(ck::checkChoiceAt(cx, ck::FRAME_Y + 2 * 13) == 0, "a tap on line A picks A");
    expect(ck::checkChoiceAt(cx, ck::FRAME_Y + 2 * 30) == 1, "a tap on line B picks B");
    expect(ck::checkChoiceAt(cx, ck::FRAME_Y + 2 * 55) == 2, "a tap on line C picks C");
    expect(ck::checkChoiceAt(cx, ck::FRAME_Y + 2 * 26 + 1) == -1, "between two lines picks nothing");
    expect(ck::checkChoiceAt(cx, ck::FRAME_Y + 2 * 5) == -1, "the title picks nothing");
    expect(ck::checkChoiceAt(20, 20) == -1, "outside the panel picks nothing");
    expect(ck::swipeOf(250, 150, 120, 165) == -1, "a swipe to the left");
    expect(ck::swipeOf(60, 150, 200, 130) == 1, "a swipe to the right");
    expect(ck::swipeOf(100, 150, 130, 150) == 0, "too short for a swipe");
    expect(ck::swipeOf(100, 60, 160, 200) == 0, "mostly downwards is no swipe");
  }

  // The high-fee rule: above 10^16 wei.
  struct FeeCase {
    const char* wei;
    bool high;
  };
  const FeeCase fees[] = {{"0", false},
                          {"441000000021000", false},
                          {"10000000000000000", false},
                          {"10000000000000001", true},
                          {"52500000000000000", true},
                          {"18446744073709551616", true},
                          {"1000000000000000000000000000000", true}};
  for (const FeeCase& f : fees) {
    uint8_t v[32];
    setU256(f.wei, v);
    if (ck::isHighFee(v) != f.high) {
      fprintf(stderr, "isHighFee(%s) should be %d\n", f.wei, f.high);
      failures++;
    }
  }

  // Lookalike rule: 3 + 3 matching end digits (or 8 together) flag; equal or
  // unrelated addresses do not.
  struct Look {
    const char* a;
    const char* b;
    bool like;
  };
  const Look looks[] = {
      {"5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", false},
      {"5aa0000000000000000000000000000000000aed", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", true},
      {"5a00000000000000000000000000000000000aed", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", false},
      {"5aaeb6100000000000000000000000000000000d", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", false},
      {"5aaeb6050000000000000000000000000000000d", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", true},
      {"fb6916095ca1df60bb79ce92ce3ea74c37c5d359", "5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", false},
  };
  for (const Look& l : looks) {
    uint8_t a[20], b[20];
    setAddress(l.a, a);
    setAddress(l.b, b);
    if ((ck::lookalikeScore(a, b) > 0) != l.like) {
      fprintf(stderr, "lookalikeScore(%s, %s) wrong\n", l.a, l.b);
      failures++;
    }
  }

  if (failures) {
    fprintf(stderr, "ck_sim: %d ui check(s) failed\n", failures);
    return 1;
  }
  fprintf(stderr, "ck_sim: samples written to %s\n", dir.c_str());
  return 0;
}

bool parseArgs(int argc, char** argv, Options& o) {
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto next = [&](long& v) {
      if (i + 1 >= argc) return false;
      v = strtol(argv[++i], nullptr, 10);
      return true;
    };
    long v = 0;
    if (a == "--state" && i + 1 < argc) {
      o.statePath = argv[++i];
    } else if (a == "--auto-button" && next(v)) {
      o.autoButtonMs = v;
    } else if (a == "--no-button") {
      o.config.requireButton = false;
    } else if (a == "--button-timeout" && next(v)) {
      o.config.buttonTimeoutMs = static_cast<uint32_t>(v);
    } else if (a == "--challenge-ttl" && next(v)) {
      o.config.challengeTtlMs = static_cast<uint32_t>(v);
    } else if (a == "--max-failures" && next(v)) {
      o.config.maxFailures = static_cast<uint32_t>(v);
    } else if (a == "--fast-lockout") {
      o.config.fastLockout = true;
    } else if (a == "--hold-ms" && next(v)) {
      o.config.holdMs = static_cast<uint32_t>(v);
    } else if (a == "--cool-unit" && next(v)) {
      o.config.coolUnitMs = static_cast<uint32_t>(v);
    } else if (a == "--setup-timeout" && next(v)) {
      o.config.setupTimeoutMs = static_cast<uint32_t>(v);
    } else if (a == "--screen-dir" && i + 1 < argc) {
      o.screenDir = argv[++i];
    } else if (a == "--render-samples" && i + 1 < argc) {
      o.samplesDir = argv[++i];
    } else if (a == "--display") {
      o.display = true;
    } else if (a == "--radio") {
      o.radio = true;
    } else if (a == "--derive" && i + 1 < argc) {
      o.deriveHex = argv[++i];
    } else {
      fprintf(stderr, "unknown or incomplete argument: %s\n", a.c_str());
      return false;
    }
  }
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  Options opt;
  if (!parseArgs(argc, argv, opt)) return 2;
  if (!opt.samplesDir.empty()) return renderSamples(opt.samplesDir);

  HostPlatform platform(opt.statePath);
  platform.wired = !opt.radio;
  if (!opt.deriveHex.empty()) return deriveMode(platform, opt.deriveHex);
  auto device = std::make_unique<ck::Device>(platform, opt.config);
  const bool screen = !opt.screenDir.empty() || opt.display;
  std::unique_ptr<ScreenRecorder> recorder;
  if (!opt.screenDir.empty()) recorder = std::make_unique<ScreenRecorder>(opt.screenDir);
  device->setDisplay(screen);
  if (!device->begin()) {
    fprintf(stderr, "ck_sim: self-test failed\n");
  }
  device->onConnect();
  fprintf(stderr, "ck_sim: ready (provisioned=%d)\n", device->provisioned() ? 1 : 0);

  std::mutex qMutex;
  std::deque<std::string> queue;
  std::atomic<bool> eof(false);
  std::thread reader([&] {
    std::string line;
    while (std::getline(std::cin, line)) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      std::lock_guard<std::mutex> lock(qMutex);
      queue.push_back(line);
    }
    eof = true;
  });

  bool wasPending = false;
  Clock::time_point pendingSince;
  bool quit = false;
  while (!quit) {
    std::deque<std::string> batch;
    {
      std::lock_guard<std::mutex> lock(qMutex);
      batch.swap(queue);
    }
    for (const auto& line : batch) {
      if (line == "!quit") {
        quit = true;
        break;
      } else if (line == "!button") {
        device->onButtonPress();
        device->onButtonRelease();
      } else if (line == "!press") {
        device->onButtonPress();
      } else if (line == "!release") {
        device->onButtonRelease();
      } else if (line == "!refuse") {
        device->refuse();
      } else if (line == "!hold") {
        // Like the ESP32: reset, then drop the link (ends the session).
        device->factoryReset();
        device->onDisconnect();
        device->onConnect();
        device->note("erased");
        fprintf(stderr, "ck_sim: factory reset by button hold\n");
      } else if (line == "!screen") {
        platform.sendLine(screenJson(*device).c_str());
      } else if (line == "!disconnect") {
        device->onDisconnect();
        device->onConnect();
      } else if (line.rfind("!pick ", 0) == 0) {
        device->answerOnScreen(static_cast<uint8_t>(atoi(line.c_str() + 6)));
      } else if (line == "!back") {
        device->pageBack();
      } else if (line == "!radio" || line == "!cable") {
        device->onDisconnect();
        platform.wired = line == "!cable";
        device->onConnect();
      } else if (line == "!reboot") {
        platform.reboot();
        device = std::make_unique<ck::Device>(platform, opt.config);
        device->setDisplay(screen);
        device->begin();
        device->onConnect();
      } else {
        device->handleLine(line.c_str(), line.size());
      }
    }
    if (quit) break;

    bool pending = device->ledMode() == ck::LedMode::AwaitingButton;
    if (pending && !wasPending) pendingSince = Clock::now();
    wasPending = pending;
    if (pending && opt.autoButtonMs >= 0 &&
        Clock::now() - pendingSince >= std::chrono::milliseconds(opt.autoButtonMs)) {
      // A quick press: enough for everything but a lookalike payment.
      device->onButtonPress();
      device->onButtonRelease();
      wasPending = false;
    }

    device->tick();
    if (recorder) recorder->update(*device);
    if (eof && batch.empty()) {
      std::lock_guard<std::mutex> lock(qMutex);
      if (queue.empty() && !pending) break;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  reader.detach();
  return 0;
}
