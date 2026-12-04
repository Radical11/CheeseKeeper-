// CheeseKeeper device core: the protocol and security state machine.
//
// This file is deliberately free of Arduino / ESP-IDF dependencies so the
// exact same logic runs on the ESP32 (cheesekeeper.ino) and on a PC
// (firmware/host/ck_sim.cpp), where it is exercised by the app's test-suite.
//
// Wire protocol: newline-delimited JSON objects. See docs/PROTOCOL.md.
//
// Protocol 3 in one paragraph: the phone opens an encrypted session with
// `hello` (ephemeral ECDH P-256, authenticated by the device's long-term
// identity key, which the phone pins at pairing, and - once paired - by the
// phone's own pairing key, so no other phone can even talk to the device).
// Inside the session the phone provisions the wallet key once; from then on
// the key never leaves the device. Each payment is a `sign` request carrying
// a password proof and the full unsigned transaction: the device hashes and
// decodes it itself, refuses anything but a plain ETH or ERC-20 transfer,
// shows what it is about to sign (serial console, and the OLED screen when one
// is fitted), and signs (secp256k1) only after the BOOT button is pressed.
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "ck_eth.h"

#define CK_FW_VERSION "3.1.0"
#define CK_PROTO_VERSION 3

namespace ck {

constexpr size_t KEY_LEN = 32;        // auth key A, unwrap key U, secret S, wallet key
constexpr size_t NONCE_LEN = 16;      // challenge nonce
constexpr size_t PUB_LEN = 65;        // uncompressed EC point 04||X||Y
constexpr size_t GCM_NONCE_LEN = 12;
constexpr size_t GCM_TAG_LEN = 16;
constexpr size_t WRAPPED_LEN = GCM_NONCE_LEN + KEY_LEN + GCM_TAG_LEN;  // stored wallet key
constexpr size_t MAX_LINE = 2304;     // longest accepted request line (sealed sign ~2 KB max)
constexpr size_t MAX_PLAIN = 1024;    // longest decrypted request
constexpr size_t MAX_OUT = 1024;      // longest response line (after sealing)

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

  // ECDH on NIST P-256 (session key agreement). Keys are a 32-byte private
  // scalar plus its uncompressed public point. p256Ecdh must reject a peer
  // point that is not on the curve and returns the 32-byte x-coordinate.
  virtual bool p256Generate(uint8_t priv[KEY_LEN], uint8_t pub[PUB_LEN]) = 0;
  virtual bool p256Ecdh(const uint8_t priv[KEY_LEN], const uint8_t ownPub[PUB_LEN],
                        const uint8_t peerPub[PUB_LEN], uint8_t out[KEY_LEN]) = 0;

  // AES-256-GCM with a 12-byte nonce and 16-byte tag.
  // encrypt: out = ciphertext || tag  (inLen + 16 bytes)
  // decrypt: in  = ciphertext || tag, out = plaintext (inLen - 16 bytes);
  //          returns false if the tag does not verify.
  virtual bool aesGcm(bool encrypt, const uint8_t key[KEY_LEN], const uint8_t nonce[GCM_NONCE_LEN],
                      const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t inLen,
                      uint8_t* out) = 0;

  // secp256k1 (Ethereum). k1Check verifies that pub belongs to priv;
  // k1Sign produces r||s (64 bytes, big-endian) over a 32-byte hash.
  virtual bool k1Check(const uint8_t priv[KEY_LEN], const uint8_t pub[PUB_LEN]) = 0;
  virtual bool k1Sign(const uint8_t priv[KEY_LEN], const uint8_t pub[PUB_LEN],
                      const uint8_t hash[32], uint8_t sig[64]) = 0;

  // Monotonic milliseconds since boot (may wrap).
  virtual uint32_t nowMs() = 0;
  // Persistent storage of small fixed-size blobs. load() returns false when
  // the key does not exist or its size differs from len.
  virtual bool storeLoad(const char* key, uint8_t* out, size_t len) = 0;
  virtual bool storeSave(const char* key, const uint8_t* data, size_t len) = 0;
  virtual bool storeErase() = 0;
  // Deliver one response line to the phone. The platform appends '\n'.
  virtual void sendLine(const char* line) = 0;
  // A transaction is waiting for the button: show the user, on the device's
  // own output (serial console, display), what will be signed.
  virtual void showTransaction(const char* text) { (void)text; }
};

// What a confirmation prompt is about (see Device::status()).
enum class Prompt : uint8_t { None, Pair, Sign, Erase };

// Snapshot of the device state for its own screen (ck_ui.h). Everything in
// it comes from the device itself, never from text the phone sent.
struct Status {
  bool faulted = false;
  bool provisioned = false;
  bool connected = false;      // a phone is connected over Bluetooth
  bool session = false;        // ... and has opened the encrypted session
  uint32_t lockedMs = 0;       // remaining lockout after wrong passwords
  uint32_t failures = 0;
  uint32_t maxFailures = 0;
  Prompt prompt = Prompt::None;
  uint32_t promptMsLeft = 0;   // until the request is refused
  uint32_t promptElapsedMs = 0;
  const TxSummary* tx = nullptr;  // Prompt::Sign: the decoded transaction
  // Outcome of the last request worth telling the user about, e.g. "signed",
  // "button_timeout", "unsupported_tx", "bad_proof" (nullptr if none yet).
  const char* notice = nullptr;
  uint32_t noticeAgeMs = 0;
};

struct Config {
  bool requireButton = true;        // physical confirmation for sign/pair/wipe
  uint32_t buttonTimeoutMs = 30000; // how long to wait for the press
  uint32_t challengeTtlMs = 60000;  // a challenge nonce is valid this long
  uint32_t maxFailures = 10;        // wrong passwords before self-wipe
  bool fastLockout = false;         // tests only: lockout delays divided by 10
};

// Lockout delay after `failures` consecutive wrong passwords:
// none for the first two, then 5 s, 15 s, 30 s, 1 min, 5 min, 15 min, 1 h.
// An attacker within radio range needs well over an hour to burn the ten
// tries that erase the device; a user who mistypes twice never waits.
uint32_t lockoutDelayMs(uint32_t failures);

// Power-on self test of the crypto primitives (RFC 4231 HMAC vector,
// AES-GCM round trip + tamper check, ECDH agreement, RNG sanity). A device
// that fails it must not be used.
bool selfTest(Platform& p);

class Device {
 public:
  Device(Platform& platform, const Config& config);

  // Load persisted state, create the identity key if needed and run the
  // self-test. Returns false on fault.
  bool begin();

  // Feed one complete request line (without the trailing newline).
  void handleLine(const char* line, size_t len);

  void onConnect();
  void onDisconnect();
  void onButtonPress();
  // Call regularly (every few ms) from the main loop.
  void tick();
  // Erase all secrets and rotate the identity key. Used by the long-press
  // reset, by `wipe` and after too many wrong passwords.
  bool factoryReset();

  LedMode ledMode() const;
  bool provisioned() const { return provisioned_; }
  // Provisioned devices are paired with one phone key: only that phone can
  // open a session.
  bool paired() const { return provisioned_; }
  bool faulted() const { return faulted_; }
  bool connected() const { return connected_; }
  bool sessionOpen() const { return session_; }
  uint32_t failures() const { return failures_; }
  // Uncompressed P-256 identity public key (pinned by the phone).
  const uint8_t* identityPub() const { return idPub_; }
  // What the screen should show right now.
  Status status() const;
  // The platform found a screen: reported to the phone in info/hello, so the
  // app can tell the user where to read the transaction.
  void setDisplay(bool present) { display_ = present; }
  // Record an outcome for the screen (also used by the platform, e.g. after a
  // factory reset by button hold).
  void note(const char* code);

 private:
  enum class Pending : uint8_t { None, Provision, Sign, Wipe };

  void dispatch(const char* line, size_t len, bool sealed);
  void cmdHello(int32_t id, const char* epkHex);
  void cmdInfo(int32_t id);
  void cmdProvision(int32_t id, const char* authHex, const char* unwrapHex, const char* keyHex,
                    const char* pubHex, const char* phoneHex);
  void cmdChallenge(int32_t id);
  void cmdVerify(int32_t id, const char* proofHex);
  void cmdSign(int32_t id, const char* proofHex, const char* unwrapHex, const char* txHex);
  void cmdWipe(int32_t id, const char* proofHex);
  void cmdCancel(int32_t id);

  // Common password-proof path. On success returns true (failure counter
  // cleared); otherwise it has already replied.
  bool checkProof(int32_t id, const char* label, const char* proofHex, const uint8_t* extra,
                  size_t extraLen);

  void completePending();
  void clearPending();
  void clearChallenge();
  void closeSession();
  bool loadIdentity();
  bool createIdentity();

  bool checkLockout(int32_t id);
  bool recordFailure();
  bool clearFailures();
  bool wrapKeyFor(const uint8_t unwrap[KEY_LEN], uint8_t out[KEY_LEN]);
  bool unwrapWalletKey(const uint8_t unwrap[KEY_LEN], uint8_t key[KEY_LEN]);

  // Replies. Once a session is open every reply is sealed.
  void emit(const char* json);
  void sendOk(int32_t id);
  void sendPendingButton(int32_t id);
  void sendError(int32_t id, const char* code, uint32_t retryMs = 0);

  Platform& p_;
  Config cfg_;

  bool faulted_ = false;
  bool display_ = false;
  const char* notice_ = nullptr;
  uint32_t noticeAt_ = 0;
  bool connected_ = false;
  bool provisioned_ = false;
  uint8_t authKey_[KEY_LEN] = {0};
  uint8_t secret_[KEY_LEN] = {0};
  uint8_t wrapped_[WRAPPED_LEN] = {0};
  uint8_t walletPub_[PUB_LEN] = {0};
  uint8_t phonePub_[PUB_LEN] = {0};  // pairing key of the one phone allowed in
  uint32_t failures_ = 0;
  uint32_t lockUntil_ = 0;
  bool locked_ = false;

  uint8_t idPriv_[KEY_LEN] = {0};
  uint8_t idPub_[PUB_LEN] = {0};

  bool session_ = false;
  bool replySealed_ = false;      // answer the current request inside the session
  uint8_t keyPd_[KEY_LEN] = {0};  // phone -> device
  uint8_t keyDp_[KEY_LEN] = {0};  // device -> phone
  uint32_t rxSeq_ = 0;
  uint32_t txSeq_ = 0;

  bool haveChallenge_ = false;
  uint8_t challenge_[NONCE_LEN] = {0};
  uint32_t challengeAt_ = 0;

  Pending pending_ = Pending::None;
  int32_t pendingId_ = -1;
  uint32_t pendingSince_ = 0;
  uint8_t pendingAuth_[KEY_LEN] = {0};
  uint8_t pendingUnwrap_[KEY_LEN] = {0};
  uint8_t pendingKey_[KEY_LEN] = {0};
  uint8_t pendingPub_[PUB_LEN] = {0};
  uint8_t pendingPhone_[PUB_LEN] = {0};
  uint8_t pendingHash_[32] = {0};
  TxSummary pendingTx_;
};

// The transaction as JSON for the phone: {"type":2,"chain":"1","nonce":"0",
// "to":"0x..","token":false,"recipient":"0x..","amount":"..","fee":".."}
// (numbers as decimal strings). The app compares it with what it meant to send.
void summaryJson(const TxSummary& s, char* out, size_t outLen);

// Helpers shared with the platforms / tests.
bool hexDecode(const char* hex, uint8_t* out, size_t outLen);
void hexEncode(const uint8_t* in, size_t len, char* out);  // out: 2*len+1
bool constantTimeEqual(const uint8_t* a, const uint8_t* b, size_t len);
void secureZero(void* p, size_t len);
// HKDF-SHA256 (RFC 5869) on top of Platform::hmacSha256; outLen <= 255*32.
bool hkdf(Platform& p, const uint8_t* salt, size_t saltLen, const uint8_t* ikm, size_t ikmLen,
          const char* info, uint8_t* out, size_t outLen);

}  // namespace ck
