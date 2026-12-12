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
//
// Protocol 4 adds four defences of the user's *decision*, all enforced by the
// device itself so a compromised phone cannot switch them off:
//  * payee memory: the device keeps its own (encrypted) list of everyone it
//    has paid and flags a new recipient, or one that merely starts and ends
//    like a known one (address poisoning), which needs a 5-second hold;
//  * cooling-off (opt-in): a first payment to a new recipient is only signed
//    after a delay, and weakening that rule waits the same delay;
//  * signing log: a counter and hash chain over every signature, shown on the
//    screen and checked by the app, so a signature the app did not ask for
//    cannot go unnoticed;
//  * phone key share: the app can mix a secret held by the phone's secure
//    hardware into the password keys (the device only records that it did).
//
// Firmware 4.2 lets a device with a screen create the wallet itself
// (`generate`): the recovery phrase comes from its own random generator, is
// shown only on its own screen, and the backup is checked with a quiz whose
// answers are letters (A/B/C) typed on the phone - so the phone never learns
// a single word. See ck_hd.h for the derivation.
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "ck_eth.h"
#include "ck_hd.h"

#define CK_FW_VERSION "4.3.1"
#define CK_PROTO_VERSION 4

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
constexpr size_t PAYEE_MAX = 64;      // recipients the device remembers (most recent first)
constexpr size_t COOL_SLOTS = 4;      // new payees cooling off at the same time
constexpr uint32_t COOL_MAX_MIN = 1440;  // longest cooling-off delay (24 h)
constexpr uint8_t BACKUP_PER_PAGE = 3;   // recovery words on one screen page
constexpr uint8_t BACKUP_PAGES = MNEMONIC_WORDS / BACKUP_PER_PAGE;
constexpr uint8_t CHECK_WORDS = 3;       // words the backup quiz asks for
constexpr uint8_t CHECK_TRIES = 3;       // wrong answers before the words are thrown away
constexpr uint8_t CHECK_CHOICES = 3;     // candidates per question (A, B, C)
constexpr uint32_t WRONG_NOTICE_MS = 5000;  // = NOTICE_MS (ck_ui.h)
constexpr uint32_t SHOW_MS = 60000;      // `show`: the receive address stays on screen this long

// A network fee above 0.01 ETH (10^16 wei; the same number in a test
// network's coin) is far above any normal payment: such a transaction is
// signed only if BOOT is held, like a payment to a lookalike address.
bool isHighFee(const uint8_t maxFee[32]);

// How a payment's recipient relates to the device's own payee list.
enum class Payee : uint8_t {
  None,       // no payment pending
  Known,      // paid before from this device
  New,        // never paid before
  Lookalike   // never paid, but starts and ends like a known payee
};

// Lookalike test used by the device (pure, also used by the tests): `addr`
// shares at least 3 leading and 3 trailing hex digits with `known`, or at
// least 8 at the two ends together, without being equal. Returns the number
// of matching end digits (0 when it is not a lookalike).
unsigned lookalikeScore(const uint8_t addr[20], const uint8_t known[20]);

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
  // The uncompressed public key (04||X||Y) of a secp256k1 private key. Only
  // needed to create a wallet on the device (`generate`).
  virtual bool k1Public(const uint8_t priv[KEY_LEN], uint8_t pub[PUB_LEN]) {
    (void)priv;
    (void)pub;
    return false;
  }

  // Monotonic milliseconds since boot (may wrap).
  virtual uint32_t nowMs() = 0;
  // Persistent storage of small fixed-size blobs. load() returns false when
  // the key does not exist or its size differs from len.
  virtual bool storeLoad(const char* key, uint8_t* out, size_t len) = 0;
  virtual bool storeSave(const char* key, const uint8_t* data, size_t len) = 0;
  virtual bool storeErase() = 0;
  // Deliver one response line to the phone. The platform appends '\n'.
  virtual void sendLine(const char* line) = 0;
  // The phone is on the USB cable, not the radio. Pairing (provision,
  // generate, finish) is accepted only then: nobody in radio range can
  // watch or meddle with the first key exchange. Defaults to false, so a
  // platform that does not say refuses pairing.
  virtual bool wiredLink() { return false; }
  // A transaction is waiting for the button: show the user, on the device's
  // own output (serial console, display), what will be signed.
  virtual void showTransaction(const char* text) { (void)text; }
};

// What a confirmation prompt is about (see Device::status()).
// Backup: the new recovery phrase, page by page; Check: the backup quiz;
// Address: the wallet's receive address, to compare with the app (`show`).
enum class Prompt : uint8_t { None, Pair, Sign, Erase, Policy, Backup, Check, Address };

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
  Payee payee = Payee::None;      // Prompt::Sign: the recipient vs the payee list
  const uint8_t* like = nullptr;  // Payee::Lookalike: the known address it imitates
  bool highFee = false;           // Prompt::Sign: the fee is above isHighFee()
  uint32_t holdMs = 0;            // lookalike or high fee: how long BOOT must be held (0: a press)
  uint32_t holdMsLeft = 0;        // > 0 while BOOT is being held for it
  const uint8_t* address = nullptr;  // Prompt::Address: the wallet's address (20 bytes)
  uint32_t policyFrom = 0;        // Prompt::Policy: cooling-off minutes now ...
  uint32_t policyTo = 0;          // ... and after the change
  // Outcome of the last request worth telling the user about, e.g. "signed",
  // "button_timeout", "unsupported_tx", "bad_proof" (nullptr if none yet).
  const char* notice = nullptr;
  uint32_t noticeAgeMs = 0;
  // Cooling-off: the policy, and the soonest request still waiting (0: none).
  uint32_t coolMinutes = 0;
  uint32_t coolMsLeft = 0;
  // Signing log: signatures made since setup and the chain head (32 bytes).
  uint32_t logCount = 0;
  const uint8_t* logHead = nullptr;
  bool phoneShare = false;        // the password keys include a phone-held secret
  // Prompt::Backup: the 12 word indices and the page shown (0..BACKUP_PAGES-1).
  const uint16_t* words = nullptr;
  uint8_t backupPage = 0;
  // Prompt::Check: question checkNum of CHECK_WORDS (checkNum > CHECK_WORDS:
  // all answered), the word number asked for (1-based) and the candidates.
  uint8_t checkNum = 0;
  uint8_t checkPos = 0;
  const uint16_t* choices = nullptr;
};

struct Config {
  bool requireButton = true;        // physical confirmation for sign/pair/wipe
  uint32_t buttonTimeoutMs = 30000; // how long to wait for the press
  uint32_t challengeTtlMs = 60000;  // a challenge nonce is valid this long
  uint32_t maxFailures = 10;        // wrong passwords before self-wipe
  bool fastLockout = false;         // tests only: lockout delays divided by 10
  uint32_t holdMs = 5000;           // BOOT hold that overrides a lookalike warning
  uint32_t coolUnitMs = 60000;      // one cooling-off "minute" (tests shorten it)
  uint32_t setupTimeoutMs = 600000; // a phrase being backed up is dropped after this idle time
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
  // The BOOT button went down / came up. A press confirms a pending request
  // at once, except a payment to a lookalike address, which needs the button
  // held for Config::holdMs (completed by tick()).
  void onButtonPress();
  void onButtonRelease();
  // "No" on the device itself (the touch screen's NO button): refuses the
  // pending request at once (`user_refused`) instead of letting it time out,
  // or puts away the receive address. Nothing else.
  void refuse();
  // Touch screen, wallet being created: the user tapped candidate `pick`
  // (0 = A) of the quiz on the screen, instead of tapping the letter in the
  // app (the phone then learns nothing about the answer). 0: right, 1: wrong
  // (the quiz starts over), 2: the third wrong answer (the words are thrown
  // away), -1: no question on the screen.
  int answerOnScreen(uint8_t pick);
  // Touch screen: back one page of the recovery phrase (a swipe).
  void pageBack();
  // Something on the screen answers the button right now: a request waiting
  // for it, the receive address, or the pages of a new recovery phrase.
  bool wantsButton() const { return pending_ != Pending::None || showing_ || setup_.active; }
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
  // BOOT is being held to confirm a payment to a lookalike address or with
  // a high fee.
  bool holding() const { return buttonDown_; }
  // Uncompressed P-256 identity public key (pinned by the phone).
  const uint8_t* identityPub() const { return idPub_; }
  // What the screen should show right now.
  Status status() const;
  // The platform found a screen: reported to the phone in info/hello, so the
  // app can tell the user where to read the transaction.
  void setDisplay(bool present) { display_ = present; }
  // A touch panel: the screen has its own NO / OK buttons (for the app's texts).
  void setTouch(bool present) { touch_ = present; }
  // A new wallet is being created on the device (phrase shown or quiz on).
  bool creating() const { return setup_.active; }
  // Record an outcome for the screen (also used by the platform, e.g. after a
  // factory reset by button hold).
  void note(const char* code);

 private:
  enum class Pending : uint8_t { None, Provision, Sign, Wipe, Policy };

  // A wallet being created on the device: the phrase while the user writes
  // it down and takes the quiz (RAM only; gone on disconnect, reboot or
  // after Config::setupTimeoutMs idle).
  struct Setup {
    bool active = false;
    uint16_t words[MNEMONIC_WORDS] = {0};
    uint8_t page = 0;              // 0..BACKUP_PAGES-1 words, BACKUP_PAGES quiz
    uint8_t answered = 0;          // quiz questions answered right
    uint8_t pos[CHECK_WORDS] = {0};       // 0-based word numbers asked for
    uint16_t choices[CHECK_CHOICES] = {0};
    uint8_t answer = 0;            // index of the right word in choices
    uint8_t wrong = 0;             // wrong answers so far
    uint32_t touched = 0;          // last button press or answer
    uint8_t auth[KEY_LEN] = {0};
    uint8_t unwrap[KEY_LEN] = {0};
    uint8_t phone[PUB_LEN] = {0};
    uint8_t share = 0;
    EthAccount account = {};
  };

  // A request waiting out the cooling-off delay (RAM only: the ESP32 has no
  // clock that survives power-off, so a reboot starts the wait again).
  struct CoolSlot {
    bool used = false;
    uint8_t to[20] = {0};
    uint32_t since = 0;
  };

  void dispatch(const char* line, size_t len, bool sealed);
  void cmdHello(int32_t id, const char* epkHex);
  void cmdInfo(int32_t id);
  void cmdProvision(int32_t id, const char* authHex, const char* unwrapHex, const char* keyHex,
                    const char* pubHex, const char* phoneHex, const char* share);
  void cmdChallenge(int32_t id);
  void cmdVerify(int32_t id, const char* proofHex);
  void cmdSign(int32_t id, const char* proofHex, const char* unwrapHex, const char* txHex);
  void cmdWipe(int32_t id, const char* proofHex);
  void cmdPolicy(int32_t id, const char* proofHex, int32_t minutes);
  void cmdCancel(int32_t id);
  void cmdGenerate(int32_t id, const char* authHex, const char* unwrapHex, const char* phoneHex,
                   const char* share, const char* entropyHex);
  void cmdConfirm(int32_t id, int32_t question, int32_t pick);
  const char* quizAnswer(uint8_t pick);
  void cmdFinish(int32_t id);
  void cmdShow(int32_t id);
  // The pending payment needs BOOT held (lookalike payee or high fee).
  bool holdNeeded() const {
    return pending_ == Pending::Sign && (pendingPayee_ == Payee::Lookalike || pendingHighFee_);
  }
  void newQuestion();
  void drawPositions();
  uint32_t randomBelow(uint32_t n);
  void endSetup();

  // Common password-proof path. On success returns true (failure counter
  // cleared); otherwise it has already replied.
  bool checkProof(int32_t id, const char* label, const char* proofHex, const uint8_t* extra,
                  size_t extraLen);

  void completePending();
  void clearPending();
  void clearChallenge();
  void closeSession();
  void dropSession();  // closeSession() + forget the challenge and any pending request
  bool loadIdentity();
  bool createIdentity();

  bool checkLockout(int32_t id);
  bool recordFailure();
  bool clearFailures();
  bool wrapKeyFor(const uint8_t unwrap[KEY_LEN], uint8_t out[KEY_LEN]);
  bool unwrapWalletKey(const uint8_t unwrap[KEY_LEN], uint8_t key[KEY_LEN]);

  // Payee list, encrypted at rest under a key derived from U and S (so a
  // flash dump does not reveal whom you pay). Loaded only while a payment
  // is being handled.
  bool payeeKey(const uint8_t unwrap[KEY_LEN], uint8_t out[KEY_LEN]);
  void loadPayees(const uint8_t unwrap[KEY_LEN]);
  bool savePayees(const uint8_t unwrap[KEY_LEN]);
  void rememberPayee(const uint8_t addr[20]);
  void forgetPayees();
  Payee classify(const uint8_t addr[20], uint8_t like[20]);

  // Cooling-off.
  uint32_t coolDelayMs() const { return coolMinutes_ * cfg_.coolUnitMs; }
  uint32_t coolWindowMs() const { return 60 * cfg_.coolUnitMs; }
  CoolSlot* findCool(const uint8_t to[20]);
  void startCool(const uint8_t to[20]);
  bool saveConfigState();

  // Signing log.
  void logGenesis();
  bool appendLog(const uint8_t hash[32]);

  // Replies. Once a session is open every reply is sealed.
  void emit(const char* json);
  void sendOk(int32_t id);
  void sendPendingButton(int32_t id);
  void sendError(int32_t id, const char* code, uint32_t retryMs = 0);
  void sendCooling(int32_t id, uint32_t retryMs, Payee payee);
  void startPending(Pending kind, int32_t id);

  Platform& p_;
  Config cfg_;

  bool faulted_ = false;
  bool display_ = false;
  bool touch_ = false;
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
  Payee pendingPayee_ = Payee::None;
  uint8_t pendingLike_[20] = {0};
  bool pendingHighFee_ = false;
  uint32_t pendingMinutes_ = 0;   // Pending::Policy: the new cooling-off delay
  uint8_t pendingShare_ = 0;      // Pending::Provision: phone share (0 none, 1 software, 2 hardware)

  bool buttonDown_ = false;       // held for a lookalike payment or a high fee
  uint32_t buttonDownAt_ = 0;

  // `show`: the receive address on screen until showUntil_ (or a press).
  bool showing_ = false;
  uint32_t showUntil_ = 0;
  uint8_t showAddr_[20] = {0};

  // Payee list (plaintext only while a payment is in progress).
  uint8_t payees_[PAYEE_MAX][20] = {{0}};
  size_t payeeCount_ = 0;

  // Cooling-off policy and the requests waiting it out.
  uint32_t coolMinutes_ = 0;
  CoolSlot cool_[COOL_SLOTS];
  bool policyWait_ = false;       // a weaker policy waiting out the current delay
  uint32_t policyWaitMinutes_ = 0;
  uint32_t policyWaitSince_ = 0;

  // Signing log.
  uint32_t logCount_ = 0;
  uint8_t logHead_[32] = {0};

  uint8_t share_ = 0;             // see pendingShare_
  uint8_t origin_ = 0;            // 1: the seed was created on this device

  Setup setup_;
  bool pendingFromSetup_ = false; // Pending::Provision finishes a `generate`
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
