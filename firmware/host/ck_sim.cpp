// ck_sim: runs the CheeseKeeper device core (firmware/cheesekeeper/ck_core.cpp)
// on a PC, speaking the same newline-delimited JSON protocol over stdin/stdout
// that the ESP32 speaks over Bluetooth LE. The Flutter test-suite drives it to
// check the app against the real firmware logic without hardware.
//
// Usage: ck_sim [--state FILE] [--auto-button MS] [--no-button]
//               [--button-timeout MS] [--challenge-ttl MS] [--max-failures N]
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

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#pragma comment(lib, "bcrypt.lib")
#else
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>
#endif

namespace {

using Clock = std::chrono::steady_clock;

class HostPlatform : public ck::Platform {
 public:
  explicit HostPlatform(std::string statePath) : statePath_(std::move(statePath)) { load(); }

  void reboot() { boot_ = Clock::now(); }

  void randomBytes(uint8_t* out, size_t len) override {
#ifdef _WIN32
    BCryptGenRandom(nullptr, out, static_cast<ULONG>(len), BCRYPT_USE_SYSTEM_PREFERRED_RNG);
#else
    RAND_bytes(out, static_cast<int>(len));
#endif
  }

  bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                  uint8_t out[32]) override {
#ifdef _WIN32
    NTSTATUS st = BCryptHash(BCRYPT_HMAC_SHA256_ALG_HANDLE, const_cast<PUCHAR>(key),
                             static_cast<ULONG>(keyLen), const_cast<PUCHAR>(msg),
                             static_cast<ULONG>(msgLen), out, 32);
    return BCRYPT_SUCCESS(st);
#else
    unsigned int outLen = 32;
    return HMAC(EVP_sha256(), key, static_cast<int>(keyLen), msg, msgLen, out, &outLen) !=
           nullptr;
#endif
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

  void sendLine(const char* line) override {
    std::lock_guard<std::mutex> lock(outMutex_);
    fputs(line, stdout);
    fputc('\n', stdout);
    fflush(stdout);
  }

 private:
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
        device->factoryReset();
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
