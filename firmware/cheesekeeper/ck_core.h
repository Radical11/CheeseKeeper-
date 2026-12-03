// CheeseKeeper device core: the protocol and security state machine.
//
// This file is deliberately free of Arduino / ESP-IDF dependencies so the
// exact same logic runs on the ESP32 (cheesekeeper.ino) and on a PC
// (firmware/host/ck_sim.cpp), where it is exercised by the app's test-suite.
//
// Wire protocol: newline-delimited JSON objects. See docs/PROTOCOL.md.
#pragma once

#include <stddef.h>
#include <stdint.h>

#define CK_FW_VERSION "1.0.0"
#define CK_PROTO_VERSION 1

namespace ck {

constexpr size_t KEY_LEN = 32;     // authKey (A) and device secret (S)
constexpr size_t NONCE_LEN = 16;   // challenge nonce
constexpr size_t MAX_LINE = 512;   // longest accepted request line
constexpr size_t MAX_OUT = 256;    // longest response line

// What the status LED should be showing. The platform turns this into a
// blink pattern.
enum class LedMode : uint8_t {
  Advertising,     // powered, waiting for the phone
  Connected,       // phone connected
  AwaitingButton,  // a request needs a physical button press
  LockedOut,       // too many wrong passwords, waiting out the delay
  Fault            // self-test failed; device refuses to operate
};

// Everything the core needs from the hardware.
class Platform {
 public:
  virtual ~Platform() {}
  // Cryptographically secure random bytes (ESP32 hardware RNG).
  virtual void randomBytes(uint8_t* out, size_t len) = 0;
  // HMAC-SHA256. Returns false on internal error.
  virtual bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* msg,
                          size_t msgLen, uint8_t out[32]) = 0;
  // Monotonic milliseconds since boot (may wrap).
  virtual uint32_t nowMs() = 0;
  // Persistent storage of small fixed-size blobs. load() returns false when
  // the key does not exist or its size differs from len.
  virtual bool storeLoad(const char* key, uint8_t* out, size_t len) = 0;
  virtual bool storeSave(const char* key, const uint8_t* data, size_t len) = 0;
  virtual bool storeErase() = 0;
  // Deliver one response line to the phone. The platform appends '\n'.
  virtual void sendLine(const char* line) = 0;
};

struct Config {
  bool requireButton = true;        // physical confirmation for secrets
  uint32_t buttonTimeoutMs = 30000; // how long to wait for the press
  uint32_t challengeTtlMs = 60000;  // a challenge nonce is valid this long
  uint32_t maxFailures = 10;        // wrong passwords before self-wipe
};

// Lockout delay after `failures` consecutive wrong proofs.
// 0,0,0 for the first three, then 1s, 2s, 4s ... capped at 5 minutes.
uint32_t lockoutDelayMs(uint32_t failures);

// Power-on self test of the crypto primitives (RFC 4231 HMAC vector and an
// RNG sanity check). A device that fails it must not be used.
bool selfTest(Platform& p);

class Device {
 public:
  Device(Platform& platform, const Config& config);

  // Load persisted state and run the self-test. Returns false on fault.
  bool begin();

  // Feed one complete request line (without the trailing newline).
  void handleLine(const char* line, size_t len);

  void onConnect();
  void onDisconnect();
  void onButtonPress();
  // Call regularly (every few ms) from the main loop.
  void tick();
  // Erase all secrets. Used by the long-press reset and by `wipe`.
  bool factoryReset();

  LedMode ledMode() const;
  bool provisioned() const { return provisioned_; }
  bool faulted() const { return faulted_; }
  bool connected() const { return connected_; }
  uint32_t failures() const { return failures_; }

 private:
  enum class Pending : uint8_t { None, Provision, Unlock, Wipe };

  void cmdInfo(int32_t id);
  void cmdProvision(int32_t id, const char* authHex);
  void cmdChallenge(int32_t id);
  void cmdProof(int32_t id, const char* cmd, const char* proofHex);
  void cmdCancel(int32_t id);

  void completePending();
  void clearPending();
  void clearChallenge();

  bool checkLockout(int32_t id);
  bool recordFailure();
  bool clearFailures();
  bool computeProof(const char* label, const uint8_t nonce[NONCE_LEN], uint8_t out[32]);
  bool secretMask(const uint8_t nonce[NONCE_LEN], uint8_t out[32]);

  void sendOk(int32_t id);
  void sendPendingButton(int32_t id);
  void sendError(int32_t id, const char* code, uint32_t retryMs = 0);

  Platform& p_;
  Config cfg_;

  bool faulted_ = false;
  bool connected_ = false;
  bool provisioned_ = false;
  uint8_t authKey_[KEY_LEN] = {0};
  uint8_t secret_[KEY_LEN] = {0};
  uint32_t failures_ = 0;
  uint32_t lockUntil_ = 0;
  bool locked_ = false;

  bool haveChallenge_ = false;
  uint8_t challenge_[NONCE_LEN] = {0};
  uint32_t challengeAt_ = 0;

  Pending pending_ = Pending::None;
  int32_t pendingId_ = -1;
  uint32_t pendingSince_ = 0;
  uint8_t pendingNonce_[NONCE_LEN] = {0};
  uint8_t pendingAuth_[KEY_LEN] = {0};
};

// Helpers shared with the platforms / tests.
bool hexDecode(const char* hex, uint8_t* out, size_t outLen);
void hexEncode(const uint8_t* in, size_t len, char* out);  // out: 2*len+1
bool constantTimeEqual(const uint8_t* a, const uint8_t* b, size_t len);
void secureZero(void* p, size_t len);

}  // namespace ck
