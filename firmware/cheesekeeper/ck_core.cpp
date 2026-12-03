#include "ck_core.h"

#include <string.h>

#include <ArduinoJson.h>

namespace ck {

namespace {

// Storage keys (NVS keys are limited to 15 characters).
const char* const KEY_AUTH = "auth";
const char* const KEY_SECRET = "secret";
const char* const KEY_FAILURES = "fails";

// Domain-separation labels. Must match lib/core/device/ck_protocol.dart.
const char* const LABEL_VERIFY = "ck-verify-v1";
const char* const LABEL_UNLOCK = "ck-unlock-v1";
const char* const LABEL_WIPE = "ck-wipe-v1";
const char* const LABEL_XPORT = "ck-xport-v1";

bool timeReached(uint32_t now, uint32_t deadline) {
  return static_cast<int32_t>(now - deadline) >= 0;
}

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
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

uint32_t lockoutDelayMs(uint32_t failures) {
  if (failures < 3) return 0;
  uint32_t shift = failures - 3;
  if (shift > 8) return 300000;
  uint32_t ms = 1000u << shift;
  return ms > 300000 ? 300000 : ms;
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

  // RNG sanity: two draws must differ and must not be all-zero.
  uint8_t r1[32], r2[32], zero[32] = {0};
  p.randomBytes(r1, sizeof(r1));
  p.randomBytes(r2, sizeof(r2));
  if (constantTimeEqual(r1, r2, sizeof(r1))) return false;
  if (constantTimeEqual(r1, zero, sizeof(r1))) return false;
  return true;
}

// ----------------------------------------------------------------- device --

Device::Device(Platform& platform, const Config& config)
    : p_(platform), cfg_(config) {}

bool Device::begin() {
  if (!selfTest(p_)) {
    faulted_ = true;
    return false;
  }
  provisioned_ = p_.storeLoad(KEY_AUTH, authKey_, KEY_LEN) &&
                 p_.storeLoad(KEY_SECRET, secret_, KEY_LEN);
  if (!provisioned_) {
    secureZero(authKey_, KEY_LEN);
    secureZero(secret_, KEY_LEN);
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
  locked_ = delay > 0;
  lockUntil_ = p_.nowMs() + delay;
  return true;
}

LedMode Device::ledMode() const {
  if (faulted_) return LedMode::Fault;
  if (pending_ != Pending::None) return LedMode::AwaitingButton;
  if (locked_) return LedMode::LockedOut;
  return connected_ ? LedMode::Connected : LedMode::Advertising;
}

void Device::onConnect() {
  connected_ = true;
  clearChallenge();
  clearPending();
}

void Device::onDisconnect() {
  connected_ = false;
  clearChallenge();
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
    sendError(id, "button_timeout");
  }
}

void Device::onButtonPress() {
  if (pending_ == Pending::None) return;
  completePending();
}

bool Device::factoryReset() {
  clearPending();
  clearChallenge();
  bool ok = p_.storeErase();
  secureZero(authKey_, KEY_LEN);
  secureZero(secret_, KEY_LEN);
  provisioned_ = false;
  failures_ = 0;
  locked_ = false;
  return ok;
}

void Device::clearChallenge() {
  haveChallenge_ = false;
  secureZero(challenge_, NONCE_LEN);
}

void Device::clearPending() {
  pending_ = Pending::None;
  pendingId_ = -1;
  secureZero(pendingNonce_, NONCE_LEN);
  secureZero(pendingAuth_, KEY_LEN);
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

  JsonDocument doc;
  DeserializationError err = deserializeJson(doc, line, len);
  if (err || !doc.is<JsonObject>()) {
    sendError(-1, "bad_json");
    return;
  }
  int32_t id = doc["id"] | -1;
  const char* cmd = doc["cmd"] | "";

  if (strcmp(cmd, "info") == 0) return cmdInfo(id);
  if (strcmp(cmd, "cancel") == 0) return cmdCancel(id);

  if (pending_ != Pending::None) return sendError(id, "busy");

  if (strcmp(cmd, "provision") == 0) return cmdProvision(id, doc["auth"] | "");
  if (strcmp(cmd, "challenge") == 0) return cmdChallenge(id);
  if (strcmp(cmd, "verify") == 0 || strcmp(cmd, "unlock") == 0 ||
      strcmp(cmd, "wipe") == 0) {
    return cmdProof(id, cmd, doc["proof"] | "");
  }
  sendError(id, "unknown_cmd");
}

// ---------------------------------------------------------------- commands --

void Device::cmdInfo(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["fw"] = CK_FW_VERSION;
  doc["proto"] = CK_PROTO_VERSION;
  doc["provisioned"] = provisioned_;
  doc["failures"] = failures_;
  doc["maxFailures"] = cfg_.maxFailures;
  uint32_t now = p_.nowMs();
  doc["lockedMs"] = (locked_ && !timeReached(now, lockUntil_)) ? (lockUntil_ - now) : 0;
  doc["button"] = cfg_.requireButton;
  doc["pending"] = pending_ != Pending::None;
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  p_.sendLine(out);
}

void Device::cmdProvision(int32_t id, const char* authHex) {
  if (provisioned_) return sendError(id, "already_provisioned");
  uint8_t auth[KEY_LEN];
  if (!hexDecode(authHex, auth, KEY_LEN)) return sendError(id, "bad_param");
  memcpy(pendingAuth_, auth, KEY_LEN);
  secureZero(auth, KEY_LEN);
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
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  p_.sendLine(out);
}

void Device::cmdProof(int32_t id, const char* cmd, const char* proofHex) {
  if (!provisioned_) return sendError(id, "not_provisioned");
  if (!checkLockout(id)) return;

  uint8_t proof[32];
  if (!hexDecode(proofHex, proof, sizeof(proof))) return sendError(id, "bad_param");
  if (!haveChallenge_) return sendError(id, "no_challenge");

  // A challenge is single-use: consume it whatever the outcome.
  uint8_t nonce[NONCE_LEN];
  memcpy(nonce, challenge_, NONCE_LEN);
  clearChallenge();

  const char* label = LABEL_VERIFY;
  Pending kind = Pending::None;
  if (strcmp(cmd, "unlock") == 0) {
    label = LABEL_UNLOCK;
    kind = Pending::Unlock;
  } else if (strcmp(cmd, "wipe") == 0) {
    label = LABEL_WIPE;
    kind = Pending::Wipe;
  }

  // Count the attempt as failed *before* checking it, so cutting power right
  // after a wrong guess can't avoid the counter.
  if (!recordFailure()) {
    secureZero(nonce, NONCE_LEN);
    return sendError(id, "storage_error");
  }

  uint8_t expected[32];
  bool computed = computeProof(label, nonce, expected);
  bool match = computed && constantTimeEqual(expected, proof, sizeof(proof));
  secureZero(expected, sizeof(expected));

  if (!match) {
    secureZero(nonce, NONCE_LEN);
    if (failures_ >= cfg_.maxFailures) {
      factoryReset();
      return sendError(id, "wiped");
    }
    return sendError(id, "bad_proof", lockoutDelayMs(failures_));
  }

  clearFailures();

  if (kind == Pending::None) {  // verify: password + device presence check
    secureZero(nonce, NONCE_LEN);
    return sendOk(id);
  }

  pending_ = kind;
  pendingId_ = id;
  pendingSince_ = p_.nowMs();
  memcpy(pendingNonce_, nonce, NONCE_LEN);
  secureZero(nonce, NONCE_LEN);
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
  sendError(pid, "cancelled");
  if (id != pid) sendOk(id);
}

void Device::completePending() {
  int32_t id = pendingId_;
  Pending kind = pending_;

  if (kind == Pending::Provision) {
    uint8_t secret[KEY_LEN];
    p_.randomBytes(secret, KEY_LEN);
    if (!p_.storeSave(KEY_AUTH, pendingAuth_, KEY_LEN) ||
        !p_.storeSave(KEY_SECRET, secret, KEY_LEN) || !clearFailures()) {
      secureZero(secret, KEY_LEN);
      clearPending();
      p_.storeErase();
      return sendError(id, "storage_error");
    }
    memcpy(authKey_, pendingAuth_, KEY_LEN);
    memcpy(secret_, secret, KEY_LEN);
    secureZero(secret, KEY_LEN);
    provisioned_ = true;
    // Deliver S to the phone, masked with a key only the password holder has.
    p_.randomBytes(pendingNonce_, NONCE_LEN);
  } else if (kind == Pending::Wipe) {
    clearPending();
    bool ok = factoryReset();
    if (!ok) return sendError(id, "storage_error");
    JsonDocument doc;
    if (id >= 0) doc["id"] = id;
    doc["ok"] = true;
    doc["wiped"] = true;
    char out[MAX_OUT];
    serializeJson(doc, out, sizeof(out));
    p_.sendLine(out);
    return;
  }

  // Provision and Unlock both answer with the masked device secret.
  uint8_t mask[32];
  if (!secretMask(pendingNonce_, mask)) {
    clearPending();
    return sendError(id, "crypto_error");
  }
  uint8_t masked[KEY_LEN];
  for (size_t i = 0; i < KEY_LEN; i++) masked[i] = secret_[i] ^ mask[i];
  secureZero(mask, sizeof(mask));

  char secretHex[KEY_LEN * 2 + 1];
  char nonceHex[NONCE_LEN * 2 + 1];
  hexEncode(masked, KEY_LEN, secretHex);
  hexEncode(pendingNonce_, NONCE_LEN, nonceHex);
  secureZero(masked, sizeof(masked));

  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  if (kind == Pending::Provision) doc["nonce"] = nonceHex;
  doc["secret"] = secretHex;
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  clearPending();
  p_.sendLine(out);
  secureZero(secretHex, sizeof(secretHex));
  secureZero(out, sizeof(out));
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

bool Device::computeProof(const char* label, const uint8_t nonce[NONCE_LEN],
                          uint8_t out[32]) {
  uint8_t msg[32 + NONCE_LEN];
  size_t labelLen = strlen(label);
  memcpy(msg, label, labelLen);
  memcpy(msg + labelLen, nonce, NONCE_LEN);
  bool ok = p_.hmacSha256(authKey_, KEY_LEN, msg, labelLen + NONCE_LEN, out);
  secureZero(msg, sizeof(msg));
  return ok;
}

bool Device::secretMask(const uint8_t nonce[NONCE_LEN], uint8_t out[32]) {
  return computeProof(LABEL_XPORT, nonce, out);
}

// ---------------------------------------------------------------- replies --

void Device::sendOk(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  p_.sendLine(out);
}

void Device::sendPendingButton(int32_t id) {
  JsonDocument doc;
  if (id >= 0) doc["id"] = id;
  doc["ok"] = true;
  doc["pending"] = "button";
  doc["timeoutMs"] = cfg_.buttonTimeoutMs;
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  p_.sendLine(out);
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
  char out[MAX_OUT];
  serializeJson(doc, out, sizeof(out));
  p_.sendLine(out);
}

}  // namespace ck
