#include "ck_core.h"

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
const uint8_t DIR_PD[4] = {'c', 'k', 'p', 'd'};  // phone -> device nonce prefix
const uint8_t DIR_DP[4] = {'c', 'k', 'd', 'p'};  // device -> phone nonce prefix

bool timeReached(uint32_t now, uint32_t deadline) {
  return static_cast<int32_t>(now - deadline) >= 0;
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
  return ok;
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
    default: st.prompt = Prompt::None; break;
  }
  if (pending_ != Pending::None) {
    uint32_t deadline = pendingSince_ + cfg_.buttonTimeoutMs;
    st.promptMsLeft = timeReached(now, deadline) ? 0 : deadline - now;
    st.promptElapsedMs = now - pendingSince_;
    if (pending_ == Pending::Sign) st.tx = &pendingTx_;
  }
  st.notice = notice_;
  st.noticeAgeMs = now - noticeAt_;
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
  closeSession();
  clearChallenge();
  if (pending_ != Pending::None) note("cancelled");
  clearPending();
}

void Device::onDisconnect() {
  connected_ = false;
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
  if (pending_ != Pending::None &&
      timeReached(now, pendingSince_ + cfg_.buttonTimeoutMs)) {
    int32_t id = pendingId_;
    clearPending();
    note("button_timeout");
    replySealed_ = true;  // pending requests always came in sealed
    sendError(id, "button_timeout");
  }
}

void Device::onButtonPress() {
  if (pending_ == Pending::None) return;
  replySealed_ = true;  // pending requests always came in sealed
  completePending();
}

bool Device::factoryReset() {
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
  if (faulted_) {
    sendError(-1, "fault");
    return;
  }
  if (len == 0) return;
  if (len > MAX_LINE) {
    sendError(-1, "too_long");
    return;
  }

  replySealed_ = false;  // a plaintext request gets a plaintext answer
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
      closeSession();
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
      closeSession();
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
  JsonDocument doc;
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

  if (strcmp(cmd, "provision") == 0) {
    return cmdProvision(id, doc["auth"] | "", doc["unwrap"] | "", doc["key"] | "",
                        doc["pub"] | "", doc["phone"] | "");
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
  static char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  emit(out);
}

void Device::cmdProvision(int32_t id, const char* authHex, const char* unwrapHex,
                          const char* keyHex, const char* pubHex, const char* phoneHex) {
  if (provisioned_) return sendError(id, "already_provisioned");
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
  pending_ = Pending::Provision;
  pendingId_ = id;
  pendingSince_ = p_.nowMs();
  if (cfg_.requireButton) {
    sendPendingButton(id);
  } else {
    completePending();
  }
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
  pending_ = Pending::Sign;
  pendingId_ = id;
  pendingSince_ = p_.nowMs();
  memcpy(pendingUnwrap_, unwrap, KEY_LEN);
  memcpy(pendingHash_, hash, sizeof(hash));
  pendingTx_ = summary;
  secureZero(unwrap, sizeof(unwrap));
  static char text[384];
  describeTransaction(summary, text, sizeof(text));
  p_.showTransaction(text);
  if (cfg_.requireButton) {
    sendPendingButton(id);
  } else {
    completePending();
  }
}

void Device::cmdWipe(int32_t id, const char* proofHex) {
  if (!checkProof(id, LABEL_WIPE, proofHex, nullptr, 0)) return;
  if (!clearFailures()) return sendError(id, "storage_error");
  pending_ = Pending::Wipe;
  pendingId_ = id;
  pendingSince_ = p_.nowMs();
  if (cfg_.requireButton) {
    sendPendingButton(id);
  } else {
    completePending();
  }
}

void Device::cmdCancel(int32_t id) {
  if (pending_ == Pending::None) return sendOk(id);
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
    ok = ok && p_.storeSave(KEY_AUTH, pendingAuth_, KEY_LEN) &&
         p_.storeSave(KEY_SECRET, secret, KEY_LEN) &&
         p_.storeSave(KEY_WRAPPED, wrapped, WRAPPED_LEN) &&
         p_.storeSave(KEY_WPUB, pendingPub_, PUB_LEN) &&
         p_.storeSave(KEY_PHONE, pendingPhone_, PUB_LEN) && clearFailures();
    secureZero(secret, sizeof(secret));
    if (!ok) {
      clearPending();
      factoryReset();
      note("storage_error");
      return sendError(id, "storage_error");
    }
    memcpy(authKey_, pendingAuth_, KEY_LEN);
    memcpy(wrapped_, wrapped, WRAPPED_LEN);
    memcpy(walletPub_, pendingPub_, PUB_LEN);
    memcpy(phonePub_, pendingPhone_, PUB_LEN);
    provisioned_ = true;
    char pubHex[PUB_LEN * 2 + 1];
    hexEncode(walletPub_, PUB_LEN, pubHex);
    doc["pub"] = pubHex;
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

  // Sign: decrypt the wallet key for the moment it takes to sign.
  uint8_t key[KEY_LEN], sig[64];
  bool ok = unwrapWalletKey(pendingUnwrap_, key) && p_.k1Sign(key, walletPub_, pendingHash_, sig);
  secureZero(key, sizeof(key));
  static char txJson[512];
  summaryJson(pendingTx_, txJson, sizeof(txJson));
  clearPending();
  note(ok ? "signed" : "crypto_error");
  if (!ok) return sendError(id, "crypto_error");
  char sigHex[129];
  hexEncode(sig, sizeof(sig), sigHex);
  doc["sig"] = sigHex;
  doc["tx"] = serialized(static_cast<const char*>(txJson));
  serializeJson(doc, out, sizeof(out));
  emit(out);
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
  }
  static char out[MAX_OUT];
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
