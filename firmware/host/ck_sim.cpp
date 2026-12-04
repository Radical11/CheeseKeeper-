// ck_sim: runs the CheeseKeeper device core (firmware/cheesekeeper/ck_core.cpp)
// on a PC, speaking the same newline-delimited JSON protocol over stdin/stdout
// that the ESP32 speaks over Bluetooth LE. The Flutter test-suite drives it to
// check the app against the real firmware logic without hardware.
//
// Usage: ck_sim [--state FILE] [--auto-button MS] [--no-button]
//               [--button-timeout MS] [--challenge-ttl MS] [--max-failures N]
//               [--fast-lockout]   (lockout delays divided by 10, for tests)
//
// Lines on stdin that start with '!' control the simulator instead:
//   !button      press the confirmation button
//   !hold        hold the button long enough for a factory reset
//   !disconnect  drop the "Bluetooth" connection (and reconnect)
//   !reboot      power-cycle the device (state reloads from --state)
//   !quit        exit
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
};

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

  HostPlatform platform(opt.statePath);
  auto device = std::make_unique<ck::Device>(platform, opt.config);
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
      } else if (line == "!hold") {
        // Like the ESP32: reset, then drop the link (ends the session).
        device->factoryReset();
        device->onDisconnect();
        device->onConnect();
        fprintf(stderr, "ck_sim: factory reset by button hold\n");
      } else if (line == "!disconnect") {
        device->onDisconnect();
        device->onConnect();
      } else if (line == "!reboot") {
        platform.reboot();
        device = std::make_unique<ck::Device>(platform, opt.config);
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
      device->onButtonPress();
      wasPending = false;
    }

    device->tick();
    if (eof && batch.empty()) {
      std::lock_guard<std::mutex> lock(qMutex);
      if (queue.empty() && !pending) break;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  reader.detach();
  return 0;
}
