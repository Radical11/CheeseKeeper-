#include "ck_core.h"

#include <stdlib.h>
#include <string.h>

#include <ArduinoJson.h>

namespace ck {

namespace {

// Storage keys (NVS keys are limited to 15 characters).
const char* const KEY_AUTH = "auth";      // A: password verifier
const char* const KEY_SECRET = "secret";  // S: device secret mixed into the key wrap
const char* const KEY_WRAPPED = "wkey";   // wallet key, AES-GCM wrapped
const char* const KEY_WPUB = "wpub";      // wallet public key (secp256k1)
const char* const KEY_PHONE = "phone3";   // pairing key of the paired phone (P-256)
const char* const KEY_FAILURES = "fails";
const char* const KEY_ID_PRIV = "idpriv"; // device identity (P-256)
const char* const KEY_ID_PUB = "idpub";
const char* const KEY_PAYEES = "payees";  // payee list, AES-GCM (see payeeKey)
const char* const KEY_LOG = "log";        // signing log: count (LE32) || head (32)
const char* const KEY_POLICY = "policy";  // cooling-off minutes (LE32)
const char* const KEY_SHARE = "share";    // 1 byte: phone key share in use (informational)
const char* const KEY_ORIGIN = "origin";  // 1 byte: 1 = seed created on this device

// Domain-separation labels. Must match lib/core/crypto/ck_crypto.dart.
const char* const LABEL_VERIFY = "ck-verify-v3";
const char* const LABEL_SIGN = "ck-sign-v3";
const char* const LABEL_WIPE = "ck-wipe-v3";
const char* const LABEL_WRAP = "ck-wrap-v3";
const char* const LABEL_WKEY_AAD = "ck-wkey-v3";
const char* const LABEL_HELLO = "ck-hello-v3";
const char* const LABEL_SESSION = "ck-session-v3";
const char* const LABEL_CONFIRM = "ck-confirm-v3";
const char* const LABEL_MSG_AAD = "ck-msg-v3";
const char* const LABEL_POLICY = "ck-policy-v4";
const char* const LABEL_PAYEES = "ck-payees-v4";
const char* const LABEL_LOG = "ck-log-v4";
const char* const LABEL_SEED = "ck-seed-v4";
const uint8_t DIR_PD[4] = {'c', 'k', 'p', 'd'};  // phone -> device nonce prefix
const uint8_t DIR_DP[4] = {'c', 'k', 'd', 'p'};  // device -> phone nonce prefix

constexpr size_t PAYEE_PLAIN = 4 + PAYEE_MAX * 20;  // count (LE16) || 2 spare || entries
constexpr size_t PAYEE_BLOB = GCM_NONCE_LEN + PAYEE_PLAIN + GCM_TAG_LEN;

bool timeReached(uint32_t now, uint32_t deadline) {
  return static_cast<int32_t>(now - deadline) >= 0;
}

void putU32le(uint8_t* b, uint32_t v) {
  b[0] = static_cast<uint8_t>(v);
  b[1] = static_cast<uint8_t>(v >> 8);
  b[2] = static_cast<uint8_t>(v >> 16);
  b[3] = static_cast<uint8_t>(v >> 24);
}

uint32_t getU32le(const uint8_t* b) {
  return static_cast<uint32_t>(b[0]) | (static_cast<uint32_t>(b[1]) << 8) |
         (static_cast<uint32_t>(b[2]) << 16) | (static_cast<uint32_t>(b[3]) << 24);
}

void putU32be(uint8_t* b, uint32_t v) {
  b[0] = static_cast<uint8_t>(v >> 24);
  b[1] = static_cast<uint8_t>(v >> 16);
  b[2] = static_cast<uint8_t>(v >> 8);
  b[3] = static_cast<uint8_t>(v);
}

unsigned nibbleAt(const uint8_t a[20], unsigned i) {
  return (i & 1) ? (a[i >> 1] & 0x0f) : (a[i >> 1] >> 4);
}

const char* payeeName(Payee p) {
  switch (p) {
    case Payee::Known: return "known";
    case Payee::New: return "new";
    case Payee::Lookalike: return "lookalike";
    default: return "none";
  }
}

const char* shareName(uint8_t s) {
  return s == 2 ? "hardware" : s == 1 ? "software" : "none";
}

// The phone share kind as stored: 0 none, 1 software, 2 hardware; -1 unknown.
int parseShare(const char* share) {
  if (share[0] == 0 || strcmp(share, "none") == 0) return 0;
  if (strcmp(share, "software") == 0) return 1;
  if (strcmp(share, "hardware") == 0) return 2;
  return -1;
}

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

void msgNonce(const uint8_t dir[4], uint32_t seq, uint8_t out[GCM_NONCE_LEN]) {
  memcpy(out, dir, 4);
  memset(out + 4, 0, 4);
  out[8] = static_cast<uint8_t>(seq >> 24);
  out[9] = static_cast<uint8_t>(seq >> 16);
  out[10] = static_cast<uint8_t>(seq >> 8);
  out[11] = static_cast<uint8_t>(seq);
}

// HMAC(key, label || a || b)
bool labelMac(Platform& p, const uint8_t* key, size_t keyLen, const char* label, const uint8_t* a,
              size_t aLen, const uint8_t* b, size_t bLen, uint8_t out[32]) {
  uint8_t msg[64 + PUB_LEN * 3];
  size_t labelLen = strlen(label);
  if (labelLen + aLen + bLen > sizeof(msg)) return false;
  memcpy(msg, label, labelLen);
  if (aLen) memcpy(msg + labelLen, a, aLen);
  if (bLen) memcpy(msg + labelLen + aLen, b, bLen);
  bool ok = p.hmacSha256(key, keyLen, msg, labelLen + aLen + bLen, out);
  secureZero(msg, sizeof(msg));
  return ok;
}

// Heap for the JSON document a decrypted request is parsed into. It holds
// U, A and, at setup, the wallet key as hex strings: every block is wiped
// before it goes back to the heap, so no copy outlives the request.
class WipingAllocator : public ArduinoJson::Allocator {
 public:
  void* allocate(size_t size) override {
    // A two-word header keeps the block aligned like malloc's own.
    size_t* p = static_cast<size_t*>(malloc(2 * sizeof(size_t) + size));
    if (p == nullptr) return nullptr;
    p[0] = size;
    return p + 2;
  }
  void deallocate(void* ptr) override {
    if (ptr == nullptr) return;
    size_t* p = static_cast<size_t*>(ptr) - 2;
    secureZero(ptr, p[0]);
    free(p);
  }
  void* reallocate(void* ptr, size_t newSize) override {
    if (ptr == nullptr) return allocate(newSize);
    size_t oldSize = (static_cast<size_t*>(ptr) - 2)[0];
    void* n = allocate(newSize);
    if (n == nullptr) return nullptr;  // the old block stays valid
    memcpy(n, ptr, oldSize < newSize ? oldSize : newSize);
    deallocate(ptr);
    return n;
  }
};

WipingAllocator wipingAllocator;

}  // namespace

// ---------------------------------------------------------------- helpers --

bool hexDecode(const char* hex, uint8_t* out, size_t outLen) {
  if (hex == nullptr) return false;
  if (strlen(hex) != outLen * 2) return false;
  for (size_t i = 0; i < outLen; i++) {
    int hi = hexNibble(hex[2 * i]);
    int lo = hexNibble(hex[2 * i + 1]);
    if (hi < 0 || lo < 0) return false;
    out[i] = static_cast<uint8_t>((hi << 4) | lo);
  }
  return true;
}

void hexEncode(const uint8_t* in, size_t len, char* out) {
  static const char* digits = "0123456789abcdef";
  for (size_t i = 0; i < len; i++) {
    out[2 * i] = digits[in[i] >> 4];
    out[2 * i + 1] = digits[in[i] & 0x0f];
  }
  out[2 * len] = '\0';
}

bool constantTimeEqual(const uint8_t* a, const uint8_t* b, size_t len) {
  uint8_t diff = 0;
  for (size_t i = 0; i < len; i++) diff |= static_cast<uint8_t>(a[i] ^ b[i]);
  return diff == 0;
}

void secureZero(void* p, size_t len) {
  volatile uint8_t* v = static_cast<volatile uint8_t*>(p);
  while (len--) *v++ = 0;
}

bool hkdf(Platform& p, const uint8_t* salt, size_t saltLen, const uint8_t* ikm, size_t ikmLen,
          const char* info, uint8_t* out, size_t outLen) {
  uint8_t prk[32];
  if (!p.hmacSha256(salt, saltLen, ikm, ikmLen, prk)) return false;
  size_t infoLen = strlen(info);
  uint8_t block[32 + 64 + 1];
  if (infoLen > 64) return false;
  uint8_t t[32];
  size_t tLen = 0;
  size_t done = 0;
  bool ok = true;
  for (uint8_t counter = 1; done < outLen && ok; counter++) {
    memcpy(block, t, tLen);
    memcpy(block + tLen, info, infoLen);
    block[tLen + infoLen] = counter;
    ok = p.hmacSha256(prk, sizeof(prk), block, tLen + infoLen + 1, t);
    tLen = 32;
    size_t n = outLen - done < 32 ? outLen - done : 32;
    memcpy(out + done, t, n);
    done += n;
  }
  secureZero(prk, sizeof(prk));
  secureZero(block, sizeof(block));
  secureZero(t, sizeof(t));
  return ok;
}

unsigned lookalikeScore(const uint8_t addr[20], const uint8_t known[20]) {
  unsigned lead = 0, trail = 0;
  while (lead < 40 && nibbleAt(addr, lead) == nibbleAt(known, lead)) lead++;
  if (lead == 40) return 0;  // the same address: a known payee, not a lookalike
  while (trail < 40 && nibbleAt(addr, 39 - trail) == nibbleAt(known, 39 - trail)) trail++;
  // Address poisoners grind addresses that match what wallets show: the first
  // and last few characters. 3+3 matching digits happen by chance once in 16
  // million pairs; 8 at the ends together, once in hundreds of millions.
  bool like = (lead >= 3 && trail >= 3) || lead + trail >= 8;
  return like ? lead + trail : 0;
}

bool isHighFee(const uint8_t maxFee[32]) {
  // 10^16 = 0x2386f26fc10000: compare the 256-bit big-endian value.
  for (int i = 0; i < 24; i++) {
    if (maxFee[i] != 0) return true;
  }
  uint64_t v = 0;
  for (int i = 24; i < 32; i++) v = (v << 8) | maxFee[i];
  return v > 10000000000000000ull;
}

uint32_t lockoutDelayMs(uint32_t failures) {
  static const uint32_t table[] = {0, 0, 0, 5000, 15000, 30000, 60000, 300000, 900000, 3600000};
  const size_t n = sizeof(table) / sizeof(table[0]);
  return failures < n ? table[failures] : table[n - 1];
}

bool selfTest(Platform& p) {
  // RFC 4231, test case 2.
  static const uint8_t key[] = {'J', 'e', 'f', 'e'};
  static const char* data = "what do ya want for nothing?";
  static const uint8_t expected[32] = {
      0x5b, 0xdc, 0xc1, 0x46, 0xbf, 0x60, 0x75, 0x4e, 0x6a, 0x04, 0x24,
      0x26, 0x08, 0x95, 0x75, 0xc7, 0x5a, 0x00, 0x3f, 0x08, 0x9d, 0x27,
      0x39, 0x83, 0x9d, 0xec, 0x58, 0xb9, 0x64, 0xec, 0x38, 0x43};
  uint8_t mac[32];
  if (!p.hmacSha256(key, sizeof(key), reinterpret_cast<const uint8_t*>(data),
                    strlen(data), mac)) {
    return false;
  }
  if (!constantTimeEqual(mac, expected, sizeof(mac))) return false;

  // Keccak-256 of the empty string (Ethereum's well-known empty hash).
  static const uint8_t emptyKeccak[32] = {
      0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c, 0x92, 0x7e, 0x7d,
      0xb2, 0xdc, 0xc7, 0x03, 0xc0, 0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82,
      0x27, 0x3b, 0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70};
  keccak256(nullptr, 0, mac);
  if (!constantTimeEqual(mac, emptyKeccak, sizeof(mac))) return false;

  // RNG sanity: two draws must differ and must not be all-zero.
  uint8_t r1[32], r2[32], zero[32] = {0};
  p.randomBytes(r1, sizeof(r1));
  p.randomBytes(r2, sizeof(r2));
  if (constantTimeEqual(r1, r2, sizeof(r1))) return false;
  if (constantTimeEqual(r1, zero, sizeof(r1))) return false;

  // AES-GCM: round trip, and a flipped bit must be rejected.
  uint8_t nonce[GCM_NONCE_LEN] = {0};
  uint8_t ct[32 + GCM_TAG_LEN], pt[32];
  if (!p.aesGcm(true, r1, nonce, r2, 8, r2, 32, ct)) return false;
  if (!p.aesGcm(false, r1, nonce, r2, 8, ct, sizeof(ct), pt)) return false;
  if (!constantTimeEqual(pt, r2, 32)) return false;
  ct[3] ^= 1;
  if (p.aesGcm(false, r1, nonce, r2, 8, ct, sizeof(ct), pt)) return false;

  // ECDH: both sides must agree.
  uint8_t aPriv[KEY_LEN], aPub[PUB_LEN], bPriv[KEY_LEN], bPub[PUB_LEN], z1[32], z2[32];
  bool ok = p.p256Generate(aPriv, aPub) && p.p256Generate(bPriv, bPub) &&
            p.p256Ecdh(aPriv, aPub, bPub, z1) && p.p256Ecdh(bPriv, bPub, aPub, z2) &&
            constantTimeEqual(z1, z2, sizeof(z1));
  secureZero(aPriv, sizeof(aPriv));
  secureZero(bPriv, sizeof(bPriv));
  secureZero(z1, sizeof(z1));
  secureZero(z2, sizeof(z2));
  secureZero(r1, sizeof(r1));
  // Hashes and phrase checksum used to create a wallet on the device.
  return ok && hdSelfTest();
}

// ----------------------------------------------------------------- device --

Device::Device(Platform& platform, const Config& config)
    : p_(platform), cfg_(config) {}

bool Device::loadIdentity() {
  return p_.storeLoad(KEY_ID_PRIV, idPriv_, KEY_LEN) && p_.storeLoad(KEY_ID_PUB, idPub_, PUB_LEN);
}

bool Device::createIdentity() {
  if (!p_.p256Generate(idPriv_, idPub_)) return false;
  return p_.storeSave(KEY_ID_PRIV, idPriv_, KEY_LEN) && p_.storeSave(KEY_ID_PUB, idPub_, PUB_LEN);
}

bool Device::begin() {
  if (!selfTest(p_)) {
    faulted_ = true;
    return false;
  }
  if (!loadIdentity() && !createIdentity()) {
    faulted_ = true;
    return false;
  }
  provisioned_ = p_.storeLoad(KEY_AUTH, authKey_, KEY_LEN) &&
                 p_.storeLoad(KEY_SECRET, secret_, KEY_LEN) &&
                 p_.storeLoad(KEY_WRAPPED, wrapped_, WRAPPED_LEN) &&
                 p_.storeLoad(KEY_WPUB, walletPub_, PUB_LEN) &&
                 p_.storeLoad(KEY_PHONE, phonePub_, PUB_LEN);
  // (A record from firmware 2.x has no phone key: the device then counts as
  // empty and is set up again from the recovery phrase.)
  if (!provisioned_) {
    secureZero(authKey_, KEY_LEN);
    secureZero(secret_, KEY_LEN);
    secureZero(wrapped_, WRAPPED_LEN);
    secureZero(phonePub_, PUB_LEN);
  } else {
    // Protocol 4 state. A wallet set up with firmware 3.x has none of it yet:
    // no cooling-off, no phone share, and its log starts now.
    uint8_t b[36];
    coolMinutes_ = p_.storeLoad(KEY_POLICY, b, 4) ? getU32le(b) : 0;
    if (coolMinutes_ > COOL_MAX_MIN) coolMinutes_ = COOL_MAX_MIN;
    uint8_t s = 0;
    share_ = p_.storeLoad(KEY_SHARE, &s, 1) && s <= 2 ? s : 0;
    uint8_t o = 0;
    origin_ = p_.storeLoad(KEY_ORIGIN, &o, 1) && o == 1 ? 1 : 0;
    if (p_.storeLoad(KEY_LOG, b, sizeof(b))) {
      logCount_ = getU32le(b);
      memcpy(logHead_, b + 4, 32);
    } else {
      logGenesis();
      putU32le(b, logCount_);
      memcpy(b + 4, logHead_, 32);
      p_.storeSave(KEY_LOG, b, sizeof(b));
    }
  }
  uint8_t f[4];
  failures_ = 0;
  if (p_.storeLoad(KEY_FAILURES, f, sizeof(f))) {
    failures_ = static_cast<uint32_t>(f[0]) | (static_cast<uint32_t>(f[1]) << 8) |
                (static_cast<uint32_t>(f[2]) << 16) |
                (static_cast<uint32_t>(f[3]) << 24);
  }
  // A reboot restarts (never skips) the current lockout delay.
  uint32_t delay = lockoutDelayMs(failures_);
  if (cfg_.fastLockout) delay /= 10;
  locked_ = delay > 0;
  lockUntil_ = p_.nowMs() + delay;
  return true;
}

Status Device::status() const {
  Status st;
  uint32_t now = p_.nowMs();
  st.faulted = faulted_;
  st.provisioned = provisioned_;
  st.connected = connected_;
  st.session = session_;
  st.lockedMs = (locked_ && !timeReached(now, lockUntil_)) ? lockUntil_ - now : 0;
  st.failures = failures_;
  st.maxFailures = cfg_.maxFailures;
  switch (pending_) {
    case Pending::Provision: st.prompt = Prompt::Pair; break;
    case Pending::Sign: st.prompt = Prompt::Sign; break;
    case Pending::Wipe: st.prompt = Prompt::Erase; break;
    case Pending::Policy: st.prompt = Prompt::Policy; break;
    default: st.prompt = Prompt::None; break;
  }
  if (pending_ != Pending::None) {
    uint32_t deadline = pendingSince_ + cfg_.buttonTimeoutMs;
    st.promptMsLeft = timeReached(now, deadline) ? 0 : deadline - now;
    st.promptElapsedMs = now - pendingSince_;
    if (pending_ == Pending::Sign) {
      st.tx = &pendingTx_;
      st.payee = pendingPayee_;
      st.highFee = pendingHighFee_;
      if (pendingPayee_ == Payee::Lookalike) st.like = pendingLike_;
      if (holdNeeded()) {
        st.holdMs = cfg_.holdMs;
        if (buttonDown_) {
          uint32_t held = now - buttonDownAt_;
          st.holdMsLeft = held < cfg_.holdMs ? cfg_.holdMs - held : 1;
        }
      }
    }
    if (pending_ == Pending::Policy) {
      st.policyFrom = coolMinutes_;
      st.policyTo = pendingMinutes_;
    }
  }
  if (pending_ == Pending::None && setup_.active) {
    if (setup_.page < BACKUP_PAGES) {
      st.prompt = Prompt::Backup;
      st.words = setup_.words;
      st.backupPage = setup_.page;
    } else {
      st.prompt = Prompt::Check;
      st.checkNum = static_cast<uint8_t>(setup_.answered + 1);
      if (setup_.answered < CHECK_WORDS) {
        st.checkPos = static_cast<uint8_t>(setup_.pos[setup_.answered] + 1);
        st.choices = setup_.choices;
      }
    }
  }
  st.notice = notice_;
  st.noticeAgeMs = now - noticeAt_;
  st.coolMinutes = coolMinutes_;
  uint32_t soonest = 0;
  auto consider = [&](uint32_t since) {
    uint32_t elapsed = now - since;
    if (elapsed < coolDelayMs()) {
      uint32_t left = coolDelayMs() - elapsed;
      if (soonest == 0 || left < soonest) soonest = left;
    }
  };
  for (const CoolSlot& s : cool_) {
    if (s.used) consider(s.since);
  }
  if (policyWait_) consider(policyWaitSince_);
  st.coolMsLeft = soonest;
  st.logCount = logCount_;
  st.logHead = provisioned_ ? logHead_ : nullptr;
  st.phoneShare = share_ != 0;
  if (st.prompt == Prompt::None && showing_ && !timeReached(now, showUntil_)) {
    st.prompt = Prompt::Address;
    st.address = showAddr_;
    st.promptMsLeft = showUntil_ - now;
  }
  return st;
}

void Device::note(const char* code) {
  notice_ = code;
  noticeAt_ = p_.nowMs();
}

LedMode Device::ledMode() const {
  if (faulted_) return LedMode::Fault;
  if (pending_ != Pending::None) return LedMode::AwaitingButton;
  if (locked_) return LedMode::LockedOut;
  return connected_ ? LedMode::Connected : LedMode::Advertising;
}

void Device::onConnect() {
  connected_ = true;
  endSetup();
  closeSession();
  clearChallenge();
  if (pending_ != Pending::None) note("cancelled");
  clearPending();
}

void Device::onDisconnect() {
  connected_ = false;
  endSetup();
  closeSession();
  clearChallenge();
  if (pending_ != Pending::None) note("cancelled");
  clearPending();
}

void Device::tick() {
  uint32_t now = p_.nowMs();
  if (locked_ && timeReached(now, lockUntil_)) locked_ = false;
  if (haveChallenge_ && timeReached(now, challengeAt_ + cfg_.challengeTtlMs)) {
    clearChallenge();
  }
  if (showing_ && timeReached(now, showUntil_)) showing_ = false;
  // A lookalike or high-fee payment held down long enough: sign it.
  if (pending_ == Pending::Sign && buttonDown_ && timeReached(now, buttonDownAt_ + cfg_.holdMs)) {
    buttonDown_ = false;
    replySealed_ = true;  // pending requests always came in sealed
    completePending();
  }
  // (No timeout while the user is holding the button down.)
  if (pending_ != Pending::None && !buttonDown_ &&
      timeReached(now, pendingSince_ + cfg_.buttonTimeoutMs)) {
    int32_t id = pendingId_;
    clearPending();
    note("button_timeout");
    replySealed_ = true;  // pending requests always came in sealed
    sendError(id, "button_timeout");
  }
  // A phrase nobody looked at for a long while is dropped (nothing was
  // stored yet: the user starts again with new words).
  if (setup_.active && pending_ == Pending::None &&
      timeReached(now, setup_.touched + cfg_.setupTimeoutMs)) {
    endSetup();
    note("setup_expired");
  }
  // Cooling-off requests not followed up within the window lapse.
  for (CoolSlot& s : cool_) {
    if (s.used && timeReached(now, s.since + coolDelayMs() + coolWindowMs())) s.used = false;
  }
  if (policyWait_ && timeReached(now, policyWaitSince_ + coolDelayMs() + coolWindowMs())) {
    policyWait_ = false;
  }
}

void Device::onButtonPress() {
  if (pending_ == Pending::None && showing_) {  // the address was checked
    showing_ = false;
    return;
  }
  if (pending_ == Pending::None) {
    // Creating a wallet: BOOT turns the pages of the phrase; after the last
    // one comes the quiz, and from the quiz BOOT goes back to the words.
    if (setup_.active && setup_.answered < CHECK_WORDS) {
      const uint32_t now = p_.nowMs();
      // After a wrong answer the first press only dismisses "WRONG" and shows
      // words 1-3 (which the message was covering).
      const bool wrongShown = notice_ != nullptr && strcmp(notice_, "wrong_word") == 0 &&
                              now - noticeAt_ < WRONG_NOTICE_MS;
      if (!wrongShown) setup_.page = static_cast<uint8_t>((setup_.page + 1) % (BACKUP_PAGES + 1));
      setup_.touched = now;
      notice_ = nullptr;
    }
    return;
  }
  // A payment to an address that imitates a known payee, or with a fee far
  // above normal, is signed only if the user holds the button down (tick()
  // completes it): a reflex press does nothing.
  if (holdNeeded()) {
    if (!buttonDown_) {
      buttonDown_ = true;
      buttonDownAt_ = p_.nowMs();
    }
    return;
  }
  replySealed_ = true;  // pending requests always came in sealed
  completePending();
}

void Device::onButtonRelease() { buttonDown_ = false; }

void Device::refuse() {
  if (pending_ == Pending::None) {
    showing_ = false;  // "done" for the receive address; nothing else to refuse
    return;
  }
  const int32_t id = pendingId_;
  clearPending();
  note("user_refused");
  replySealed_ = true;  // pending requests always came in sealed
  sendError(id, "user_refused");
}

bool Device::factoryReset() {
  endSetup();
  showing_ = false;
  clearPending();
  clearChallenge();
  bool ok = p_.storeErase();
  secureZero(authKey_, KEY_LEN);
  secureZero(secret_, KEY_LEN);
  secureZero(wrapped_, WRAPPED_LEN);
  secureZero(walletPub_, PUB_LEN);
  secureZero(phonePub_, PUB_LEN);
  provisioned_ = false;
  failures_ = 0;
  locked_ = false;
  coolMinutes_ = 0;
  for (CoolSlot& s : cool_) s = CoolSlot();
  policyWait_ = false;
  logCount_ = 0;
  secureZero(logHead_, sizeof(logHead_));
  share_ = 0;
  origin_ = 0;
  forgetPayees();
  // A reset device is a new device: phones paired with the old identity
  // will refuse to talk to it until they are paired again.
  ok = createIdentity() && ok;
  return ok;
}

void Device::clearChallenge() {
  haveChallenge_ = false;
  secureZero(challenge_, NONCE_LEN);
}

void Device::clearPending() {
  pending_ = Pending::None;
  pendingId_ = -1;
  secureZero(pendingAuth_, KEY_LEN);
  secureZero(pendingUnwrap_, KEY_LEN);
  secureZero(pendingKey_, KEY_LEN);
  secureZero(pendingPub_, PUB_LEN);
  secureZero(pendingPhone_, PUB_LEN);
  secureZero(pendingHash_, sizeof(pendingHash_));
  pendingTx_ = TxSummary();
  pendingPayee_ = Payee::None;
  secureZero(pendingLike_, sizeof(pendingLike_));
  pendingMinutes_ = 0;
  pendingShare_ = 0;
  pendingFromSetup_ = false;
  pendingHighFee_ = false;
  buttonDown_ = false;
  forgetPayees();
}

// A broken sealed frame ends the session, and with it everything the session
// asked for: a pending request is never completed (or answered in clear)
// outside the session it came from.
void Device::dropSession() {
  endSetup();
  closeSession();
  clearChallenge();
  if (pending_ != Pending::None) note("cancelled");
  clearPending();
}

void Device::closeSession() {
  session_ = false;
  secureZero(keyPd_, KEY_LEN);
  secureZero(keyDp_, KEY_LEN);
  rxSeq_ = 0;
  txSeq_ = 0;
}

// ---------------------------------------------------------------- dispatch --

void Device::handleLine(const char* line, size_t len) {
  replySealed_ = false;  // until the line turns out to be a sealed request
  if (faulted_) {
    sendError(-1, "fault");
    return;
  }
  if (len == 0) return;
  if (len > MAX_LINE) {
    sendError(-1, "too_long");
    return;
  }

  JsonDocument doc;
  DeserializationError err = deserializeJson(doc, line, len);
  if (err || !doc.is<JsonObject>()) {
    sendError(-1, "bad_json");
    return;
  }

  // Sealed request: {"s": seq, "c": hex(ciphertext || tag)}
  if (!doc["c"].isNull()) {
    if (!session_) return sendError(-1, "need_session");
    const char* ctHex = doc["c"] | "";
    uint32_t seq = doc["s"] | 0xffffffffu;
    size_t ctLen = strlen(ctHex) / 2;
    if (seq != rxSeq_ || ctLen <= GCM_TAG_LEN || ctLen > MAX_PLAIN + GCM_TAG_LEN) {
      dropSession();
      return sendError(-1, "bad_session");
    }
    static uint8_t ct[MAX_PLAIN + GCM_TAG_LEN];
    static char plain[MAX_PLAIN + 1];
    uint8_t nonce[GCM_NONCE_LEN];
    msgNonce(DIR_PD, seq, nonce);
    bool ok = hexDecode(ctHex, ct, ctLen) &&
              p_.aesGcm(false, keyPd_, nonce, reinterpret_cast<const uint8_t*>(LABEL_MSG_AAD),
                        strlen(LABEL_MSG_AAD), ct, ctLen, reinterpret_cast<uint8_t*>(plain));
    if (!ok) {
      dropSession();
      return sendError(-1, "bad_session");
    }
    rxSeq_++;
    replySealed_ = true;
    size_t plainLen = ctLen - GCM_TAG_LEN;
    plain[plainLen] = 0;
    doc.clear();
    dispatch(plain, plainLen, true);
    secureZero(plain, sizeof(plain));
    secureZero(ct, sizeof(ct));
    return;
  }
  doc.clear();
  dispatch(line, len, false);
}

void Device::dispatch(const char* line, size_t len, bool sealed) {
  JsonDocument doc(&wipingAllocator);
  DeserializationError err = deserializeJson(doc, line, len);
  if (err || !doc.is<JsonObject>()) {
    sendError(-1, "bad_json");
    return;
  }
  int32_t id = doc["id"] | -1;
  const char* cmd = doc["cmd"] | "";

  if (strcmp(cmd, "info") == 0) return cmdInfo(id);
  if (strcmp(cmd, "hello") == 0) return cmdHello(id, doc["epk"] | "");

  // Everything else only inside the encrypted session.
  if (!sealed) return sendError(id, "need_session");

  if (strcmp(cmd, "cancel") == 0) return cmdCancel(id);
  if (pending_ != Pending::None) return sendError(id, "busy");

  if (strcmp(cmd, "generate") == 0) {
    return cmdGenerate(id, doc["auth"] | "", doc["unwrap"] | "", doc["phone"] | "",
                       doc["share"] | "", doc["entropy"] | "");
  }
  if (strcmp(cmd, "confirm") == 0) {
    return cmdConfirm(id, doc["q"].is<int32_t>() ? doc["q"].as<int32_t>() : -1,
                      doc["pick"].is<int32_t>() ? doc["pick"].as<int32_t>() : -1);
  }
  if (strcmp(cmd, "finish") == 0) return cmdFinish(id);
  if (strcmp(cmd, "show") == 0) return cmdShow(id);
  if (strcmp(cmd, "provision") == 0) {
    return cmdProvision(id, doc["auth"] | "", doc["unwrap"] | "", doc["key"] | "",
                        doc["pub"] | "", doc["phone"] | "", doc["share"] | "");
  }
  if (strcmp(cmd, "policy") == 0) {
    return cmdPolicy(id, doc["proof"] | "", doc["coolMin"].is<int32_t>() ? doc["coolMin"].as<int32_t>() : -1);
  }
  if (strcmp(cmd, "challenge") == 0) return cmdChallenge(id);
  if (strcmp(cmd, "verify") == 0) return cmdVerify(id, doc["proof"] | "");
  if (strcmp(cmd, "sign") == 0) {
    return cmdSign(id, doc["proof"] | "", doc["unwrap"] | "", doc["tx"] | "");
  }
  if (strcmp(cmd, "wipe") == 0) return cmdWipe(id, doc["proof"] | "");
  sendError(id, "unknown_cmd");
}

// ---------------------------------------------------------------- commands --

void Device::cmdHello(int32_t id, const char* epkHex) {
  uint8_t peer[PUB_LEN];
  if (!hexDecode(epkHex, peer, PUB_LEN) || peer[0] != 0x04) return sendError(id, "bad_param");

  // A new session replaces the old one and anything it had in flight.
  endSetup();
  closeSession();
  clearChallenge();
  if (pending_ != Pending::None) note("cancelled");
  clearPending();

  // Paired device: the session also needs the phone's pairing key (z3), so
  // only that phone can open it - anyone else's first sealed message fails
  // to decrypt. That stops strangers in radio range from guessing passwords
  // or running the device into its self-wipe.
  const bool paired = provisioned_;
  uint8_t ePriv[KEY_LEN], ePub[PUB_LEN];
  uint8_t z[96];       // z1 (eph-eph) || z2 (identity-eph) || z3 (eph-phone pairing key)
  uint8_t th[32];      // transcript hash
  uint8_t okm[96];     // keyPd || keyDp || keyConfirm
  uint8_t conf[32];
  uint8_t transcript[PUB_LEN * 4];
  const size_t zLen = paired ? 96 : 64;
  const size_t tLen = paired ? PUB_LEN * 4 : PUB_LEN * 3;
  bool ok = p_.p256Generate(ePriv, ePub) && p_.p256Ecdh(ePriv, ePub, peer, z) &&
            p_.p256Ecdh(idPriv_, idPub_, peer, z + 32) &&
            (!paired || p_.p256Ecdh(ePriv, ePub, phonePub_, z + 64));
  if (ok) {
    memcpy(transcript, peer, PUB_LEN);
    memcpy(transcript + PUB_LEN, ePub, PUB_LEN);
    memcpy(transcript + 2 * PUB_LEN, idPub_, PUB_LEN);
    if (paired) memcpy(transcript + 3 * PUB_LEN, phonePub_, PUB_LEN);
    ok = p_.hmacSha256(reinterpret_cast<const uint8_t*>(LABEL_HELLO), strlen(LABEL_HELLO),
                       transcript, tLen, th) &&
         hkdf(p_, th, sizeof(th), z, zLen, LABEL_SESSION, okm, sizeof(okm)) &&
         labelMac(p_, okm + 64, 32, LABEL_CONFIRM, nullptr, 0, nullptr, 0, conf);
  }
  secureZero(ePriv, sizeof(ePriv));
  secureZero(z, sizeof(z));
  if (!ok) {
    secureZero(okm, sizeof(okm));
    return sendError(id, "crypto_error");
  }

  char epk[PUB_LEN * 2 + 1], idk[PUB_LEN * 2 + 1], confHex[65];
  hexEncode(ePub, PUB_LEN, epk);
  hexEncode(idPub_, PUB_LEN, idk);
  hexEncode(conf, sizeof(conf), confHex);
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["proto"] = CK_PROTO_VERSION;
  doc["fw"] = CK_FW_VERSION;
  doc["provisioned"] = provisioned_;
  doc["paired"] = paired;
  doc["display"] = display_;
  doc["seedgen"] = display_;  // can create the wallet itself (needs a screen)
  if (touch_) doc["touch"] = true;
  doc["epk"] = epk;
  doc["idk"] = idk;
  doc["conf"] = confHex;
  static char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  emit(out);  // still plaintext: the session starts after this reply

  memcpy(keyPd_, okm, KEY_LEN);
  memcpy(keyDp_, okm + 32, KEY_LEN);
  secureZero(okm, sizeof(okm));
  secureZero(conf, sizeof(conf));
  rxSeq_ = 0;
  txSeq_ = 0;
  session_ = true;
}

void Device::cmdInfo(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["fw"] = CK_FW_VERSION;
  doc["proto"] = CK_PROTO_VERSION;
  doc["provisioned"] = provisioned_;
  doc["paired"] = provisioned_;
  doc["failures"] = failures_;
  doc["maxFailures"] = cfg_.maxFailures;
  uint32_t now = p_.nowMs();
  doc["lockedMs"] = (locked_ && !timeReached(now, lockUntil_)) ? (lockUntil_ - now) : 0;
  doc["button"] = cfg_.requireButton;
  doc["pending"] = pending_ != Pending::None;
  doc["session"] = session_;
  doc["display"] = display_;
  doc["seedgen"] = display_;
  if (touch_) doc["touch"] = true;
  if (session_ && replySealed_ && setup_.active) {
    doc["setup"] = setup_.page < BACKUP_PAGES ? "words"
                   : setup_.answered < CHECK_WORDS ? "check"
                                                   : "checked";
  }
  // The rest only to the paired phone, inside the session (a plaintext info
  // is visible to anyone in radio range).
  if (session_ && replySealed_ && provisioned_) {
    doc["coolMin"] = coolMinutes_;
    doc["share"] = shareName(share_);
    doc["seed"] = origin_ ? "device" : "phone";
    char head[65];
    hexEncode(logHead_, sizeof(logHead_), head);
    JsonObject log = doc["log"].to<JsonObject>();
    log["n"] = logCount_;
    log["head"] = head;
    JsonArray cooling = doc["cooling"].to<JsonArray>();
    for (const CoolSlot& s : cool_) {
      if (!s.used) continue;
      char to[43];
      hexAddress(s.to, to);
      uint32_t elapsed = now - s.since;
      JsonObject e = cooling.add<JsonObject>();
      e["to"] = to;
      e["readyMs"] = elapsed < coolDelayMs() ? coolDelayMs() - elapsed : 0;
    }
    if (policyWait_) {
      uint32_t elapsed = now - policyWaitSince_;
      JsonObject e = cooling.add<JsonObject>();
      e["coolMin"] = policyWaitMinutes_;
      e["readyMs"] = elapsed < coolDelayMs() ? coolDelayMs() - elapsed : 0;
    }
  }
  static char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

void Device::cmdProvision(int32_t id, const char* authHex, const char* unwrapHex,
                          const char* keyHex, const char* pubHex, const char* phoneHex,
                          const char* share) {
  if (provisioned_) return sendError(id, "already_provisioned");
  if (!p_.wiredLink()) return sendError(id, "cable_only");
  if (setup_.active) return sendError(id, "busy");
  uint8_t probe[KEY_LEN];
  // The phone's pairing key must be a valid P-256 point (ECDH rejects others).
  bool ok = hexDecode(authHex, pendingAuth_, KEY_LEN) &&
            hexDecode(unwrapHex, pendingUnwrap_, KEY_LEN) &&
            hexDecode(keyHex, pendingKey_, KEY_LEN) && hexDecode(pubHex, pendingPub_, PUB_LEN) &&
            hexDecode(phoneHex, pendingPhone_, PUB_LEN) && pendingPhone_[0] == 0x04 &&
            p_.p256Ecdh(idPriv_, idPub_, pendingPhone_, probe) &&
            p_.k1Check(pendingKey_, pendingPub_);
  secureZero(probe, sizeof(probe));
  if (!ok) {
    clearPending();
    return sendError(id, "bad_param");
  }
  // Whether the app mixes a phone-held secret into the password keys. The
  // device cannot check it; it reports it back so another phone knows it
  // cannot unlock this wallet with the password alone.
  const int kind = parseShare(share);
  if (kind < 0) {
    clearPending();
    return sendError(id, "bad_param");
  }
  pendingShare_ = static_cast<uint8_t>(kind);
  startPending(Pending::Provision, id);
}

// ------------------------------------------------- wallet made on the device --
//
// generate -> the phrase on the screen, BOOT turns the pages -> quiz: the
// screen shows "word #n?" with three candidates A/B/C and the phone sends
// back only the letter (confirm) -> finish -> the usual pairing prompt and
// BOOT press -> stored like a provisioned key. The phrase never leaves the
// device: not over Bluetooth, not on the serial console.

uint32_t Device::randomBelow(uint32_t n) {
  const uint32_t limit = 0xffffffffu - (0xffffffffu % n);  // no modulo bias
  uint32_t r;
  do {
    uint8_t b[4];
    p_.randomBytes(b, sizeof(b));
    r = getU32le(b);
  } while (r >= limit);
  return r % n;
}

void Device::endSetup() { secureZero(&setup_, sizeof(setup_)); }

// The words the quiz asks for: CHECK_WORDS different ones, in order.
void Device::drawPositions() {
  for (uint8_t i = 0; i < CHECK_WORDS; i++) {
    bool taken;
    do {
      setup_.pos[i] = static_cast<uint8_t>(randomBelow(MNEMONIC_WORDS));
      taken = false;
      for (uint8_t j = 0; j < i; j++) taken = taken || setup_.pos[j] == setup_.pos[i];
    } while (taken);
  }
  for (uint8_t i = 1; i < CHECK_WORDS; i++) {  // insertion sort: three numbers
    for (uint8_t j = i; j > 0 && setup_.pos[j - 1] > setup_.pos[j]; j--) {
      const uint8_t t = setup_.pos[j];
      setup_.pos[j] = setup_.pos[j - 1];
      setup_.pos[j - 1] = t;
    }
  }
}

// Three candidates for the current question, the right one at a random place.
void Device::newQuestion() {
  const uint16_t right = setup_.words[setup_.pos[setup_.answered]];
  setup_.answer = static_cast<uint8_t>(randomBelow(CHECK_CHOICES));
  for (uint8_t i = 0; i < CHECK_CHOICES; i++) {
    if (i == setup_.answer) {
      setup_.choices[i] = right;
      continue;
    }
    uint16_t w;
    bool taken;
    do {
      w = static_cast<uint16_t>(randomBelow(2048));
      taken = w == right;
      for (uint8_t j = 0; j < i; j++) taken = taken || setup_.choices[j] == w;
    } while (taken);
    setup_.choices[i] = w;
  }
}

void Device::cmdGenerate(int32_t id, const char* authHex, const char* unwrapHex,
                         const char* phoneHex, const char* share, const char* entropyHex) {
  if (provisioned_) return sendError(id, "already_provisioned");
  if (!p_.wiredLink()) return sendError(id, "cable_only");
  // The words can only be shown on the device's own screen.
  if (!display_) return sendError(id, "no_display");
  endSetup();  // a new request starts over with new words
  Setup& s = setup_;
  uint8_t probe[KEY_LEN], extra[32];
  size_t extraLen = 0;
  const int kind = parseShare(share);
  bool ok = kind >= 0 && hexDecode(authHex, s.auth, KEY_LEN) &&
            hexDecode(unwrapHex, s.unwrap, KEY_LEN) && hexDecode(phoneHex, s.phone, PUB_LEN) &&
            s.phone[0] == 0x04 && p_.p256Ecdh(idPriv_, idPub_, s.phone, probe);
  if (ok && entropyHex[0]) {
    ok = strlen(entropyHex) == 64 && hexDecode(entropyHex, extra, sizeof(extra));
    extraLen = sizeof(extra);
  }
  secureZero(probe, sizeof(probe));
  if (!ok) {
    secureZero(extra, sizeof(extra));
    endSetup();
    return sendError(id, "bad_param");
  }
  s.share = static_cast<uint8_t>(kind);

  // 128 bits from the device's hardware generator. The phone may add its own
  // randomness: mixed in with HMAC keyed by the device's draw, it cannot make
  // the result predictable, and it helps if the device's generator is weak.
  uint8_t dev[32], mixed[32], seed[SEED_LEN];
  p_.randomBytes(dev, sizeof(dev));
  ok = labelMac(p_, dev, sizeof(dev), LABEL_SEED, extra, extraLen, nullptr, 0, mixed);
  if (ok) {
    bip39FromEntropy(mixed, s.words);
    bip39Seed(s.words, seed);
    ok = deriveEthAccount(p_, seed, s.account);
  }
  secureZero(dev, sizeof(dev));
  secureZero(mixed, sizeof(mixed));
  secureZero(seed, sizeof(seed));
  secureZero(extra, sizeof(extra));
  if (!ok) {
    endSetup();
    return sendError(id, "crypto_error");
  }
  drawPositions();
  s.active = true;
  s.page = 0;
  s.answered = 0;
  s.touched = p_.nowMs();
  newQuestion();
  notice_ = nullptr;

  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["words"] = MNEMONIC_WORDS;
  doc["pages"] = BACKUP_PAGES;
  doc["checks"] = CHECK_WORDS;
  doc["choices"] = CHECK_CHOICES;
  char out[160];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

// The user picked candidate `pick` (0 = A) for quiz question `question`.
void Device::cmdConfirm(int32_t id, int32_t question, int32_t pick) {
  if (!setup_.active) return sendError(id, "no_setup");
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  char out[96];
  if (setup_.answered >= CHECK_WORDS) {
    doc["done"] = true;
    serializeJson(doc, out, sizeof(out));
    return emit(out);
  }
  if (question != setup_.answered + 1) return sendError(id, "stale");
  // The letters mean something only while the device shows them.
  if (setup_.page != BACKUP_PAGES) return sendError(id, "not_shown");
  if (pick < 0 || pick >= CHECK_CHOICES) return sendError(id, "bad_param");
  const char* err = quizAnswer(static_cast<uint8_t>(pick));
  if (err != nullptr) return sendError(id, err);
  const bool done = setup_.answered >= CHECK_WORDS;
  doc["done"] = done;
  if (!done) doc["next"] = setup_.answered + 1;
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

// The user picked candidate `pick` for the question on the screen, in the
// app or on the touch screen. nullptr when it was right, else the error.
const char* Device::quizAnswer(uint8_t pick) {
  setup_.touched = p_.nowMs();
  if (pick != setup_.answer) {
    // Guessing does not get past the quiz: a wrong answer starts it over
    // (other words asked, after the words again), and CHECK_TRIES of them
    // throw the phrase away, so the user starts again with new words.
    if (++setup_.wrong >= CHECK_TRIES) {
      endSetup();
      note("backup_failed");
      return "backup_failed";
    }
    setup_.answered = 0;
    setup_.page = 0;
    drawPositions();
    newQuestion();
    note("wrong_word");
    return "wrong_word";
  }
  setup_.answered++;
  if (setup_.answered < CHECK_WORDS) newQuestion();
  return nullptr;
}

int Device::answerOnScreen(uint8_t pick) {
  if (pending_ != Pending::None || !setup_.active || setup_.answered >= CHECK_WORDS ||
      setup_.page != BACKUP_PAGES || pick >= CHECK_CHOICES) {
    return -1;
  }
  const char* err = quizAnswer(pick);
  if (err == nullptr) return 0;
  return strcmp(err, "wrong_word") == 0 ? 1 : 2;
}

void Device::pageBack() {
  if (pending_ != Pending::None || !setup_.active || setup_.answered >= CHECK_WORDS) return;
  if (setup_.page > 0 && setup_.page < BACKUP_PAGES) setup_.page--;
  setup_.touched = p_.nowMs();
  notice_ = nullptr;
}

// Backup checked: store the wallet after the usual pairing prompt.
void Device::cmdFinish(int32_t id) {
  if (!setup_.active) return sendError(id, "no_setup");
  if (setup_.answered < CHECK_WORDS) return sendError(id, "not_checked");
  if (!p_.wiredLink()) return sendError(id, "cable_only");
  memcpy(pendingAuth_, setup_.auth, KEY_LEN);
  memcpy(pendingUnwrap_, setup_.unwrap, KEY_LEN);
  memcpy(pendingKey_, setup_.account.priv, KEY_LEN);
  memcpy(pendingPub_, setup_.account.pub, PUB_LEN);
  memcpy(pendingPhone_, setup_.phone, PUB_LEN);
  pendingShare_ = setup_.share;
  pendingFromSetup_ = true;
  setup_.touched = p_.nowMs();
  startPending(Pending::Provision, id);
}

// Shows the wallet's own address on the screen, so the user can check the
// one the app displays for receiving (malware on the phone could swap it).
// The address is computed here from the stored public key.
void Device::cmdShow(int32_t id) {
  if (!provisioned_) return sendError(id, "not_provisioned");
  uint8_t h[32];
  keccak256(walletPub_ + 1, PUB_LEN - 1, h);
  memcpy(showAddr_, h + 12, 20);
  showing_ = true;
  showUntil_ = p_.nowMs() + SHOW_MS;
  char addr[43];
  checksumAddress(showAddr_, addr);
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["address"] = addr;
  doc["showMs"] = SHOW_MS;
  char out[128];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

void Device::cmdChallenge(int32_t id) {
  if (!provisioned_) return sendError(id, "not_provisioned");
  p_.randomBytes(challenge_, NONCE_LEN);
  haveChallenge_ = true;
  challengeAt_ = p_.nowMs();
  char hex[NONCE_LEN * 2 + 1];
  hexEncode(challenge_, NONCE_LEN, hex);
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["nonce"] = hex;
  static char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

bool Device::checkProof(int32_t id, const char* label, const char* proofHex,
                        const uint8_t* extra, size_t extraLen) {
  if (!provisioned_) {
    sendError(id, "not_provisioned");
    return false;
  }
  if (!checkLockout(id)) return false;

  uint8_t proof[32];
  if (!hexDecode(proofHex, proof, sizeof(proof))) {
    sendError(id, "bad_param");
    return false;
  }
  if (!haveChallenge_) {
    sendError(id, "no_challenge");
    return false;
  }

  // A challenge is single-use: consume it whatever the outcome.
  uint8_t nonce[NONCE_LEN];
  memcpy(nonce, challenge_, NONCE_LEN);
  clearChallenge();

  // Count the attempt as failed *before* checking it, so cutting power right
  // after a wrong guess can't avoid the counter.
  if (!recordFailure()) {
    secureZero(nonce, NONCE_LEN);
    sendError(id, "storage_error");
    return false;
  }

  uint8_t expected[32];
  bool computed = labelMac(p_, authKey_, KEY_LEN, label, nonce, NONCE_LEN, extra, extraLen,
                           expected);
  bool match = computed && constantTimeEqual(expected, proof, sizeof(proof));
  secureZero(expected, sizeof(expected));
  secureZero(nonce, NONCE_LEN);

  if (!match) {
    if (failures_ >= cfg_.maxFailures) {
      factoryReset();
      note("wiped");
      sendError(id, "wiped");
      closeSession();
      return false;
    }
    uint32_t delay = lockoutDelayMs(failures_);
    if (cfg_.fastLockout) delay /= 10;
    note("bad_proof");
    sendError(id, "bad_proof", delay);
    return false;
  }
  return true;  // the caller clears the counter once everything checks out
}

void Device::cmdVerify(int32_t id, const char* proofHex) {
  if (!checkProof(id, LABEL_VERIFY, proofHex, nullptr, 0)) return;
  if (!clearFailures()) return sendError(id, "storage_error");
  sendOk(id);
}

void Device::cmdSign(int32_t id, const char* proofHex, const char* unwrapHex,
                     const char* txHex) {
  // The device signs only a transaction it has decoded itself. It hashes the
  // bytes on its own, so what it shows is exactly what it signs.
  static uint8_t tx[MAX_TX];
  size_t txLen = strlen(txHex) / 2;
  uint8_t hash[32], unwrap[KEY_LEN];
  if (txLen == 0 || txLen > MAX_TX || strlen(txHex) != txLen * 2 || !hexDecode(txHex, tx, txLen) ||
      !hexDecode(unwrapHex, unwrap, KEY_LEN)) {
    return sendError(id, "bad_param");
  }
  TxSummary summary;
  const char* refusal = parseTransaction(tx, txLen, summary);
  if (refusal != nullptr) {
    secureZero(unwrap, sizeof(unwrap));
    note(refusal);  // the user sees on the device why nothing was signed
    return sendError(id, refusal);
  }
  keccak256(tx, txLen, hash);
  if (!checkProof(id, LABEL_SIGN, proofHex, hash, sizeof(hash))) {
    secureZero(unwrap, sizeof(unwrap));
    return;
  }
  // The unwrap key comes from the same password as the proof. Check it now
  // (before asking for the button) by opening the wrapped wallet key.
  uint8_t key[KEY_LEN];
  bool ok = unwrapWalletKey(unwrap, key);
  secureZero(key, sizeof(key));
  if (!ok) {  // right proof, wrong unwrap key: someone holding A but not the password
    secureZero(unwrap, sizeof(unwrap));
    if (failures_ >= cfg_.maxFailures) {
      factoryReset();
      note("wiped");
      sendError(id, "wiped");
      closeSession();
      return;
    }
    uint32_t delay = lockoutDelayMs(failures_);
    if (cfg_.fastLockout) delay /= 10;
    note("bad_proof");
    return sendError(id, "bad_proof", delay);  // already counted by checkProof()
  }
  if (!clearFailures()) {
    secureZero(unwrap, sizeof(unwrap));
    return sendError(id, "storage_error");
  }

  // Who is being paid, compared with the device's own payee list.
  loadPayees(unwrap);
  uint8_t like[20] = {0};
  Payee payee = classify(summary.recipient, like);

  // Cooling-off: a first payment to a new recipient waits out the delay.
  // The first request starts the clock; the same request after the delay
  // (within the following hour) goes on to the button as usual.
  if (coolMinutes_ > 0 && payee != Payee::Known) {
    uint32_t now = p_.nowMs();
    CoolSlot* slot = findCool(summary.recipient);
    uint32_t elapsed = slot ? now - slot->since : 0;
    if (slot == nullptr || elapsed < coolDelayMs()) {
      if (slot == nullptr) startCool(summary.recipient);
      forgetPayees();
      secureZero(unwrap, sizeof(unwrap));
      note(slot == nullptr ? "cooling_started" : "cooling_off");
      return sendCooling(id, slot == nullptr ? coolDelayMs() : coolDelayMs() - elapsed, payee);
    }
  }

  memcpy(pendingUnwrap_, unwrap, KEY_LEN);
  memcpy(pendingHash_, hash, sizeof(hash));
  pendingTx_ = summary;
  pendingPayee_ = payee;
  pendingHighFee_ = isHighFee(summary.maxFee);
  memcpy(pendingLike_, like, sizeof(like));
  secureZero(unwrap, sizeof(unwrap));
  static char text[512];
  describeTransaction(summary, text, sizeof(text));
  size_t n = strlen(text);
  if (pendingHighFee_) {
    snprintf(text + n, sizeof(text) - n, " [HIGH FEE: hold BOOT %u s to sign anyway]",
             static_cast<unsigned>(cfg_.holdMs / 1000));
    n = strlen(text);
  }
  if (payee == Payee::New) {
    snprintf(text + n, sizeof(text) - n, " [NEW PAYEE: never paid from this device]");
  } else if (payee == Payee::Lookalike) {
    char a[43];
    checksumAddress(like, a);
    snprintf(text + n, sizeof(text) - n,
             " [WARNING: LOOKALIKE of %s, which you paid before. Hold BOOT %u s to sign anyway]", a,
             static_cast<unsigned>(cfg_.holdMs / 1000));
  } else {
    snprintf(text + n, sizeof(text) - n, " [known payee]");
  }
  p_.showTransaction(text);
  startPending(Pending::Sign, id);
}

void Device::cmdWipe(int32_t id, const char* proofHex) {
  if (!checkProof(id, LABEL_WIPE, proofHex, nullptr, 0)) return;
  if (!clearFailures()) return sendError(id, "storage_error");
  startPending(Pending::Wipe, id);
}

void Device::cmdPolicy(int32_t id, const char* proofHex, int32_t minutes) {
  if (minutes < 0 || static_cast<uint32_t>(minutes) > COOL_MAX_MIN) return sendError(id, "bad_param");
  uint8_t extra[4];
  putU32be(extra, static_cast<uint32_t>(minutes));
  if (!checkProof(id, LABEL_POLICY, proofHex, extra, sizeof(extra))) return;
  if (!clearFailures()) return sendError(id, "storage_error");
  const uint32_t m = static_cast<uint32_t>(minutes);
  if (m == coolMinutes_) {
    policyWait_ = false;
    JsonDocument doc;
    if (id >= 0) doc["id"] = id;
    doc["ok"] = true;
    doc["coolMin"] = coolMinutes_;
    char out[96];
    serializeJson(doc, out, sizeof(out));
    return emit(out);
  }
  // Weakening the rule (shorter delay, or off) is itself held back by the
  // current delay, so nobody can talk the user into switching it off and
  // paying straight away. Making it stricter takes effect at once.
  if (m < coolMinutes_) {
    uint32_t now = p_.nowMs();
    bool same = policyWait_ && policyWaitMinutes_ == m;
    uint32_t elapsed = now - policyWaitSince_;
    if (!same) {
      policyWait_ = true;
      policyWaitMinutes_ = m;
      policyWaitSince_ = now;
      note("cooling_started");
      return sendCooling(id, coolDelayMs(), Payee::None);
    }
    if (elapsed < coolDelayMs()) {
      note("cooling_off");
      return sendCooling(id, coolDelayMs() - elapsed, Payee::None);
    }
  }
  pendingMinutes_ = m;
  startPending(Pending::Policy, id);
}

void Device::startPending(Pending kind, int32_t id) {
  showing_ = false;  // a request needs the screen
  pending_ = kind;
  pendingId_ = id;
  pendingSince_ = p_.nowMs();
  if (cfg_.requireButton) {
    sendPendingButton(id);
  } else {
    completePending();
  }
}

void Device::cmdCancel(int32_t id) {
  if (pending_ == Pending::None) {
    if (setup_.active) {
      endSetup();
      note("cancelled");
    }
    return sendOk(id);
  }
  int32_t pid = pendingId_;
  clearPending();
  note("cancelled");
  sendError(pid, "cancelled");
  if (id != pid) sendOk(id);
}

void Device::completePending() {
  int32_t id = pendingId_;
  Pending kind = pending_;
  static char out[MAX_OUT];
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;

  if (kind == Pending::Provision) {
    const bool fromSetup = pendingFromSetup_;
    uint8_t origin = fromSetup ? 1 : 0;
    uint8_t secret[KEY_LEN], wrapKey[KEY_LEN], wrapped[WRAPPED_LEN];
    uint8_t aad[16 + PUB_LEN];
    size_t aadLabel = strlen(LABEL_WKEY_AAD);
    memcpy(aad, LABEL_WKEY_AAD, aadLabel);
    memcpy(aad + aadLabel, pendingPub_, PUB_LEN);
    p_.randomBytes(secret, KEY_LEN);
    p_.randomBytes(wrapped, GCM_NONCE_LEN);
    memcpy(secret_, secret, KEY_LEN);  // wrapKeyFor() reads secret_
    bool ok = wrapKeyFor(pendingUnwrap_, wrapKey) &&
              p_.aesGcm(true, wrapKey, wrapped, aad, aadLabel + PUB_LEN, pendingKey_, KEY_LEN,
                        wrapped + GCM_NONCE_LEN);
    secureZero(wrapKey, sizeof(wrapKey));
    // Fresh protocol 4 state: no cooling-off, an empty payee list and a log
    // that starts from the wallet key.
    memcpy(walletPub_, pendingPub_, PUB_LEN);
    logGenesis();
    uint8_t logRec[36], policy[4] = {0, 0, 0, 0};
    putU32le(logRec, logCount_);
    memcpy(logRec + 4, logHead_, 32);
    ok = ok && p_.storeSave(KEY_AUTH, pendingAuth_, KEY_LEN) &&
         p_.storeSave(KEY_SECRET, secret, KEY_LEN) &&
         p_.storeSave(KEY_WRAPPED, wrapped, WRAPPED_LEN) &&
         p_.storeSave(KEY_WPUB, pendingPub_, PUB_LEN) &&
         p_.storeSave(KEY_PHONE, pendingPhone_, PUB_LEN) &&
         p_.storeSave(KEY_LOG, logRec, sizeof(logRec)) &&
         p_.storeSave(KEY_POLICY, policy, sizeof(policy)) &&
         p_.storeSave(KEY_SHARE, &pendingShare_, 1) && p_.storeSave(KEY_ORIGIN, &origin, 1) &&
         clearFailures();
    secureZero(secret, sizeof(secret));
    if (!ok) {
      clearPending();
      factoryReset();
      note("storage_error");
      return sendError(id, "storage_error");
    }
    memcpy(authKey_, pendingAuth_, KEY_LEN);
    memcpy(wrapped_, wrapped, WRAPPED_LEN);
    memcpy(phonePub_, pendingPhone_, PUB_LEN);
    coolMinutes_ = 0;
    share_ = pendingShare_;
    origin_ = origin;
    provisioned_ = true;
    char pubHex[PUB_LEN * 2 + 1];
    hexEncode(walletPub_, PUB_LEN, pubHex);
    doc["pub"] = pubHex;
    if (fromSetup) {
      // The public account key MetaMask needs (no secret in it).
      char acct[67], cc[65];
      hexEncode(setup_.account.acctPub, sizeof(setup_.account.acctPub), acct);
      hexEncode(setup_.account.acctChain, sizeof(setup_.account.acctChain), cc);
      JsonObject a = doc["account"].to<JsonObject>();
      a["pub"] = acct;
      a["cc"] = cc;
      a["pfp"] = setup_.account.parentFp;
      a["mfp"] = setup_.account.masterFp;
      doc["seed"] = "device";
      endSetup();
    }
    clearPending();
    note("paired");
    serializeJson(doc, out, sizeof(out));
    return emit(out);
  }

  if (kind == Pending::Wipe) {
    clearPending();
    bool reset = factoryReset();
    note(reset ? "erased" : "storage_error");
    if (!reset) return sendError(id, "storage_error");
    doc["wiped"] = true;
    serializeJson(doc, out, sizeof(out));
    emit(out);
    closeSession();  // the identity this session was opened with is gone
    return;
  }

  if (kind == Pending::Policy) {
    uint8_t b[4];
    putU32le(b, pendingMinutes_);
    uint32_t minutes = pendingMinutes_;
    clearPending();
    if (!p_.storeSave(KEY_POLICY, b, sizeof(b))) {
      note("storage_error");
      return sendError(id, "storage_error");
    }
    coolMinutes_ = minutes;
    policyWait_ = false;
    if (coolMinutes_ == 0) {
      for (CoolSlot& s : cool_) s = CoolSlot();
    }
    note("policy_set");
    doc["coolMin"] = coolMinutes_;
    serializeJson(doc, out, sizeof(out));
    return emit(out);
  }

  // Sign: decrypt the wallet key for the moment it takes to sign.
  uint8_t key[KEY_LEN], sig[64];
  bool ok = unwrapWalletKey(pendingUnwrap_, key) && p_.k1Sign(key, walletPub_, pendingHash_, sig);
  secureZero(key, sizeof(key));
  if (!ok) {
    clearPending();
    note("crypto_error");
    return sendError(id, "crypto_error");
  }
  // The log counts the signature before it leaves the device: a signature
  // that is not in the log is never released.
  if (!appendLog(pendingHash_)) {
    secureZero(sig, sizeof(sig));
    clearPending();
    note("storage_error");
    return sendError(id, "storage_error");
  }
  // From now on this recipient is a known payee. (If saving the list fails
  // it just counts as new again next time.)
  const Payee payee = pendingPayee_;
  rememberPayee(pendingTx_.recipient);
  savePayees(pendingUnwrap_);
  CoolSlot* slot = findCool(pendingTx_.recipient);
  if (slot) slot->used = false;
  static char txJson[512];
  summaryJson(pendingTx_, txJson, sizeof(txJson));
  clearPending();
  note("signed");
  char sigHex[129], head[65];
  hexEncode(sig, sizeof(sig), sigHex);
  hexEncode(logHead_, sizeof(logHead_), head);
  doc["sig"] = sigHex;
  doc["tx"] = serialized(static_cast<const char*>(txJson));
  doc["payee"] = payeeName(payee);
  JsonObject log = doc["log"].to<JsonObject>();
  log["n"] = logCount_;
  log["head"] = head;
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

// ----------------------------------------------------------------- payees --

// Key for the payee list: HMAC(U, "ck-payees-v4" || S), like the wallet key's
// wrap key it needs the password and this device.
bool Device::payeeKey(const uint8_t unwrap[KEY_LEN], uint8_t out[KEY_LEN]) {
  return labelMac(p_, unwrap, KEY_LEN, LABEL_PAYEES, secret_, KEY_LEN, nullptr, 0, out);
}

void Device::forgetPayees() {
  secureZero(payees_, sizeof(payees_));
  payeeCount_ = 0;
}

void Device::loadPayees(const uint8_t unwrap[KEY_LEN]) {
  forgetPayees();
  static uint8_t blob[PAYEE_BLOB];
  static uint8_t plain[PAYEE_PLAIN];
  if (!p_.storeLoad(KEY_PAYEES, blob, sizeof(blob))) return;  // none yet
  uint8_t k[KEY_LEN];
  bool ok = payeeKey(unwrap, k) &&
            p_.aesGcm(false, k, blob, reinterpret_cast<const uint8_t*>(LABEL_PAYEES),
                      strlen(LABEL_PAYEES), blob + GCM_NONCE_LEN, PAYEE_PLAIN + GCM_TAG_LEN, plain);
  secureZero(k, sizeof(k));
  if (ok) {
    size_t n = static_cast<size_t>(plain[0]) | (static_cast<size_t>(plain[1]) << 8);
    if (n > PAYEE_MAX) n = PAYEE_MAX;
    memcpy(payees_, plain + 4, n * 20);
    payeeCount_ = n;
  }
  secureZero(plain, sizeof(plain));
}

bool Device::savePayees(const uint8_t unwrap[KEY_LEN]) {
  static uint8_t blob[PAYEE_BLOB];
  static uint8_t plain[PAYEE_PLAIN];
  memset(plain, 0, sizeof(plain));
  plain[0] = static_cast<uint8_t>(payeeCount_);
  plain[1] = static_cast<uint8_t>(payeeCount_ >> 8);
  memcpy(plain + 4, payees_, payeeCount_ * 20);
  p_.randomBytes(blob, GCM_NONCE_LEN);
  uint8_t k[KEY_LEN];
  bool ok = payeeKey(unwrap, k) &&
            p_.aesGcm(true, k, blob, reinterpret_cast<const uint8_t*>(LABEL_PAYEES),
                      strlen(LABEL_PAYEES), plain, PAYEE_PLAIN, blob + GCM_NONCE_LEN) &&
            p_.storeSave(KEY_PAYEES, blob, sizeof(blob));
  secureZero(k, sizeof(k));
  secureZero(plain, sizeof(plain));
  return ok;
}

// Most recent first; the oldest drops off a full list.
void Device::rememberPayee(const uint8_t addr[20]) {
  size_t at = payeeCount_;
  for (size_t i = 0; i < payeeCount_; i++) {
    if (memcmp(payees_[i], addr, 20) == 0) {
      at = i;
      break;
    }
  }
  if (at == payeeCount_) {  // new: make room
    if (payeeCount_ < PAYEE_MAX) payeeCount_++;
    at = payeeCount_ - 1;
  }
  memmove(payees_[1], payees_[0], at * 20);
  memcpy(payees_[0], addr, 20);
}

Payee Device::classify(const uint8_t addr[20], uint8_t like[20]) {
  unsigned best = 0;
  for (size_t i = 0; i < payeeCount_; i++) {
    if (memcmp(payees_[i], addr, 20) == 0) return Payee::Known;
    unsigned score = lookalikeScore(addr, payees_[i]);
    if (score > best) {
      best = score;
      memcpy(like, payees_[i], 20);
    }
  }
  return best > 0 ? Payee::Lookalike : Payee::New;
}

// ------------------------------------------------------------ cooling-off --

Device::CoolSlot* Device::findCool(const uint8_t to[20]) {
  uint32_t now = p_.nowMs();
  for (CoolSlot& s : cool_) {
    if (s.used && timeReached(now, s.since + coolDelayMs() + coolWindowMs())) s.used = false;
    if (s.used && memcmp(s.to, to, 20) == 0) return &s;
  }
  return nullptr;
}

void Device::startCool(const uint8_t to[20]) {
  CoolSlot* slot = nullptr;
  for (CoolSlot& s : cool_) {
    if (!s.used) {
      slot = &s;
      break;
    }
  }
  if (slot == nullptr) {  // all busy: replace the oldest request
    slot = &cool_[0];
    for (CoolSlot& s : cool_) {
      if (static_cast<int32_t>(s.since - slot->since) < 0) slot = &s;
    }
  }
  slot->used = true;
  memcpy(slot->to, to, 20);
  slot->since = p_.nowMs();
}

// -------------------------------------------------------------- signing log --

// head0 = keccak256("ck-log-v4" || wallet public key)
void Device::logGenesis() {
  uint8_t buf[16 + PUB_LEN];
  size_t l = strlen(LABEL_LOG);
  memcpy(buf, LABEL_LOG, l);
  memcpy(buf + l, walletPub_, PUB_LEN);
  keccak256(buf, l + PUB_LEN, logHead_);
  logCount_ = 0;
}

// head_n = keccak256("ck-log-v4" || head_n-1 || n (BE32) || signed hash)
bool Device::appendLog(const uint8_t hash[32]) {
  uint8_t buf[16 + 32 + 4 + 32];
  size_t l = strlen(LABEL_LOG);
  uint32_t n = logCount_ + 1;
  memcpy(buf, LABEL_LOG, l);
  memcpy(buf + l, logHead_, 32);
  putU32be(buf + l + 32, n);
  memcpy(buf + l + 36, hash, 32);
  uint8_t head[32];
  keccak256(buf, l + 68, head);
  uint8_t rec[36];
  putU32le(rec, n);
  memcpy(rec + 4, head, 32);
  if (!p_.storeSave(KEY_LOG, rec, sizeof(rec))) return false;
  logCount_ = n;
  memcpy(logHead_, head, 32);
  return true;
}

// --------------------------------------------------------------- security --

bool Device::checkLockout(int32_t id) {
  uint32_t now = p_.nowMs();
  if (locked_ && !timeReached(now, lockUntil_)) {
    sendError(id, "locked", lockUntil_ - now);
    return false;
  }
  locked_ = false;
  return true;
}

bool Device::recordFailure() {
  failures_++;
  uint8_t f[4] = {static_cast<uint8_t>(failures_), static_cast<uint8_t>(failures_ >> 8),
                  static_cast<uint8_t>(failures_ >> 16),
                  static_cast<uint8_t>(failures_ >> 24)};
  bool ok = p_.storeSave(KEY_FAILURES, f, sizeof(f));
  uint32_t delay = lockoutDelayMs(failures_);
  if (cfg_.fastLockout) delay /= 10;
  locked_ = delay > 0;
  lockUntil_ = p_.nowMs() + delay;
  return ok;
}

bool Device::clearFailures() {
  failures_ = 0;
  locked_ = false;
  uint8_t f[4] = {0, 0, 0, 0};
  return p_.storeSave(KEY_FAILURES, f, sizeof(f));
}

// K = HMAC(U, "ck-wrap-v3" || S): needs the password (U) and this device (S).
bool Device::wrapKeyFor(const uint8_t unwrap[KEY_LEN], uint8_t out[KEY_LEN]) {
  return labelMac(p_, unwrap, KEY_LEN, LABEL_WRAP, secret_, KEY_LEN, nullptr, 0, out);
}

bool Device::unwrapWalletKey(const uint8_t unwrap[KEY_LEN], uint8_t key[KEY_LEN]) {
  uint8_t wrapKey[KEY_LEN];
  uint8_t aad[16 + PUB_LEN];
  size_t aadLabel = strlen(LABEL_WKEY_AAD);
  memcpy(aad, LABEL_WKEY_AAD, aadLabel);
  memcpy(aad + aadLabel, walletPub_, PUB_LEN);
  bool ok = wrapKeyFor(unwrap, wrapKey) &&
            p_.aesGcm(false, wrapKey, wrapped_, aad, aadLabel + PUB_LEN, wrapped_ + GCM_NONCE_LEN,
                      KEY_LEN + GCM_TAG_LEN, key);
  secureZero(wrapKey, sizeof(wrapKey));
  return ok;
}

// ---------------------------------------------------------------- replies --

void Device::emit(const char* json) {
  // An answer to a sealed request never goes out in clear: if the session is
  // gone, the answer is dropped.
  if (replySealed_ && !session_) return;
  if (!session_ || !replySealed_) {
    p_.sendLine(json);
    return;
  }
  size_t len = strlen(json);
  static uint8_t ct[MAX_OUT];
  static char line[MAX_OUT * 2 + 48];
  if (len + GCM_TAG_LEN > sizeof(ct)) {
    p_.sendLine("{\"ok\":false,\"err\":\"fault\"}");
    return;
  }
  uint8_t nonce[GCM_NONCE_LEN];
  msgNonce(DIR_DP, txSeq_, nonce);
  if (!p_.aesGcm(true, keyDp_, nonce, reinterpret_cast<const uint8_t*>(LABEL_MSG_AAD),
                 strlen(LABEL_MSG_AAD), reinterpret_cast<const uint8_t*>(json), len, ct)) {
    p_.sendLine("{\"ok\":false,\"err\":\"crypto_error\"}");
    return;
  }
  int n = snprintf(line, sizeof(line), "{\"s\":%lu,\"c\":\"", static_cast<unsigned long>(txSeq_));
  hexEncode(ct, len + GCM_TAG_LEN, line + n);
  size_t end = n + 2 * (len + GCM_TAG_LEN);
  line[end] = '"';
  line[end + 1] = '}';
  line[end + 2] = 0;
  txSeq_++;
  p_.sendLine(line);
  secureZero(ct, sizeof(ct));
}

void Device::sendOk(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  char out[96];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

void Device::sendPendingButton(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["pending"] = "button";
  doc["timeoutMs"] = cfg_.buttonTimeoutMs;
  static char txJson[512];
  if (pending_ == Pending::Sign) {
    summaryJson(pendingTx_, txJson, sizeof(txJson));
    doc["tx"] = serialized(static_cast<const char*>(txJson));
    doc["payee"] = payeeName(pendingPayee_);
    if (pendingPayee_ == Payee::Lookalike) {
      char like[43];
      hexAddress(pendingLike_, like);
      doc["like"] = like;
    }
    if (pendingHighFee_) doc["feeHigh"] = true;
    if (holdNeeded()) doc["holdMs"] = cfg_.holdMs;
  }
  if (pending_ == Pending::Policy) doc["coolMin"] = pendingMinutes_;
  static char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

// The request has to wait out the cooling-off delay: try again in retryMs.
void Device::sendCooling(int32_t id, uint32_t retryMs, Payee payee) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = false;
  doc["err"] = "cooling_off";
  doc["retryMs"] = retryMs;
  doc["coolMin"] = coolMinutes_;
  if (payee != Payee::None) doc["payee"] = payeeName(payee);
  char out[192];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

void summaryJson(const TxSummary& s, char* out, size_t outLen) {
  char to[43], recipient[43], amount[80], fee[80], chain[24], nonce[24];
  hexAddress(s.to, to);
  hexAddress(s.recipient, recipient);
  u256ToDecimal(s.amount, amount);
  u256ToDecimal(s.maxFee, fee);
  u64ToDecimal(s.chainId, chain);
  u64ToDecimal(s.nonce, nonce);
  JsonDocument doc;
  doc["type"] = s.type;
  doc["chain"] = chain;
  doc["nonce"] = nonce;
  doc["to"] = to;
  doc["token"] = s.token;
  doc["recipient"] = recipient;
  doc["amount"] = amount;
  doc["fee"] = fee;
  serializeJson(doc, out, outLen);
}

void Device::sendError(int32_t id, const char* code, uint32_t retryMs) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = false;
  doc["err"] = code;
  if (retryMs > 0) doc["retryMs"] = retryMs;
  if (strcmp(code, "bad_proof") == 0) {
    doc["failures"] = failures_;
    doc["maxFailures"] = cfg_.maxFailures;
  }
  char out[192];
  serializeJson(doc, out, sizeof(out));
  // Session failures are reported in clear: the phone can no longer decrypt.
  if (strcmp(code, "bad_session") == 0 || strcmp(code, "need_session") == 0) {
    p_.sendLine(out);
    return;
  }
  emit(out);
}

}  // namespace ck
