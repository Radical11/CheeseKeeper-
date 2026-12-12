// CheeseKeeper ESP32 firmware.
//
// The ESP32 is the signer of the CheeseKeeper wallet. It keeps the wallet's
// private key (encrypted under a key that also needs the user's password)
// and signs Ethereum transactions only after (1) a password-derived
// challenge/response proof and (2) a press of the BOOT button. It decodes
// every transaction itself and signs only plain ETH / ERC-20 transfers. The
// key never leaves the device. The phone talks to it over an encrypted
// session (ECDH P-256 + AES-256-GCM) authenticated by the device's identity
// key and by the pairing key of the one phone it was set up with.
//
// Optional: a 128x64 SSD1306 / SH1106 OLED on I2C, or a 320x240 ILI9341
// colour TFT with its touch panel (see ck_config.h). With a screen the
// device shows each transaction - amount, full recipient address, fee - from
// its own decoding, so the phone's display never has to be trusted; with the
// touch panel its big NO / OK buttons answer like the BOOT button.
//
// Board:   any ESP32 with Bluetooth LE (ESP32-WROOM-32 DevKit recommended)
// Core:    Arduino-ESP32 4.x  (Boards Manager: "esp32" by Espressif)
// Library: ArduinoJson 7.x
// See firmware/README.md for wiring, flashing and the LED codes.

#include <Arduino.h>
#include <BLE.h>
#include <Preferences.h>
#include <esp_bt.h>
#include <esp_gap_ble_api.h>
#include <esp_mac.h>
#include <esp_random.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <mbedtls/md.h>
#include <psa/crypto.h>

#include "ck_config.h"
#include "ck_core.h"
#include "ck_oled.h"
#include "ck_tft.h"
#include "ck_tftui.h"
#include "ck_touch.h"
#include "ck_ui.h"

// Declared before any function so the Arduino builder's auto-generated
// prototypes can refer to it.
enum EventType : uint8_t { EV_LINE, EV_CONNECT, EV_DISCONNECT };
struct Event {
  uint8_t type;
  uint16_t len;
  char data[ck::MAX_LINE + 1];
};

// ------------------------------------------------------------- platform --

static bool usbActive = false;  // the app talks over the USB cable (Web Serial)
static bool usbLinkActive() { return usbActive; }

static Preferences prefs;
static BLEServer bleServer;
static BLECharacteristic rspChar;
static BLECharacteristic cmdChar;
static volatile uint16_t peerMtu = 23;

class Esp32Platform : public ck::Platform {
 public:
  void randomBytes(uint8_t* out, size_t len) override { esp_fill_random(out, len); }

  // HMAC (RFC 2104) built on the public SHA-256 API: the one-shot
  // mbedtls_md_hmac() is no longer public in mbedTLS 4 / TF-PSA-Crypto.
  // Verified at boot by the RFC 4231 self-test in ck::Device::begin().
  bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                  uint8_t out[32]) override {
    uint8_t k[64] = {0};
    uint8_t pad[64];
    uint8_t inner[32];
    bool ok = true;
    if (keyLen > sizeof(k)) {
      ok = sha256(key, keyLen, nullptr, 0, k);
    } else {
      memcpy(k, key, keyLen);
    }
    for (size_t i = 0; i < sizeof(pad); i++) pad[i] = k[i] ^ 0x36;
    ok = ok && sha256(pad, sizeof(pad), msg, msgLen, inner);
    for (size_t i = 0; i < sizeof(pad); i++) pad[i] = k[i] ^ 0x5c;
    ok = ok && sha256(pad, sizeof(pad), inner, sizeof(inner), out);
    ck::secureZero(k, sizeof(k));
    ck::secureZero(pad, sizeof(pad));
    ck::secureZero(inner, sizeof(inner));
    return ok;
  }

  // SHA-256 of a || b.
  static bool sha256(const uint8_t* a, size_t aLen, const uint8_t* b, size_t bLen, uint8_t out[32]) {
    const mbedtls_md_info_t* info = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
    if (info == nullptr) return false;
    mbedtls_md_context_t ctx;
    mbedtls_md_init(&ctx);
    bool ok = mbedtls_md_setup(&ctx, info, 0) == 0 && mbedtls_md_starts(&ctx) == 0 &&
              (aLen == 0 || mbedtls_md_update(&ctx, a, aLen) == 0) &&
              (bLen == 0 || mbedtls_md_update(&ctx, b, bLen) == 0) && mbedtls_md_finish(&ctx, out) == 0;
    mbedtls_md_free(&ctx);
    return ok;
  }

  // ---- PSA crypto (TF-PSA-Crypto in Arduino-ESP32 4.x) ----------------------

  static bool importKey(psa_key_type_t type, size_t bits, psa_key_usage_t usage, psa_algorithm_t alg,
                        const uint8_t* data, size_t len, mbedtls_svc_key_id_t* key) {
    psa_key_attributes_t a = PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&a, type);
    psa_set_key_bits(&a, bits);
    psa_set_key_usage_flags(&a, usage);
    psa_set_key_algorithm(&a, alg);
    psa_status_t st = psa_import_key(&a, data, len, key);
    psa_reset_key_attributes(&a);
    return st == PSA_SUCCESS;
  }

  static constexpr psa_key_type_t P256 = PSA_KEY_TYPE_ECC_KEY_PAIR(PSA_ECC_FAMILY_SECP_R1);
  static constexpr psa_key_type_t K1 = PSA_KEY_TYPE_ECC_KEY_PAIR(PSA_ECC_FAMILY_SECP_K1);
  static constexpr psa_algorithm_t K1_ALG = PSA_ALG_DETERMINISTIC_ECDSA(PSA_ALG_SHA_256);

  bool p256Generate(uint8_t priv[32], uint8_t pub[65]) override {
    psa_key_attributes_t a = PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&a, P256);
    psa_set_key_bits(&a, 256);
    psa_set_key_usage_flags(&a, PSA_KEY_USAGE_DERIVE | PSA_KEY_USAGE_EXPORT);
    psa_set_key_algorithm(&a, PSA_ALG_ECDH);
    mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
    size_t privLen = 0, pubLen = 0;
    bool ok = psa_generate_key(&a, &key) == PSA_SUCCESS &&
              psa_export_key(key, priv, 32, &privLen) == PSA_SUCCESS && privLen == 32 &&
              psa_export_public_key(key, pub, 65, &pubLen) == PSA_SUCCESS && pubLen == 65;
    psa_destroy_key(key);
    psa_reset_key_attributes(&a);
    return ok;
  }

  bool p256Ecdh(const uint8_t priv[32], const uint8_t*, const uint8_t peerPub[65],
                uint8_t out[32]) override {
    mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
    if (!importKey(P256, 256, PSA_KEY_USAGE_DERIVE, PSA_ALG_ECDH, priv, 32, &key)) return false;
    size_t len = 0;
    // Rejects points that are not on the curve.
    bool ok = psa_raw_key_agreement(PSA_ALG_ECDH, key, peerPub, 65, out, 32, &len) == PSA_SUCCESS &&
              len == 32;
    psa_destroy_key(key);
    return ok;
  }

  bool aesGcm(bool encrypt, const uint8_t key[32], const uint8_t nonce[12], const uint8_t* aad,
              size_t aadLen, const uint8_t* in, size_t inLen, uint8_t* out) override {
    if (!encrypt && inLen < 16) return false;
    mbedtls_svc_key_id_t k = MBEDTLS_SVC_KEY_ID_INIT;
    if (!importKey(PSA_KEY_TYPE_AES, 256, PSA_KEY_USAGE_ENCRYPT | PSA_KEY_USAGE_DECRYPT, PSA_ALG_GCM,
                   key, 32, &k)) {
      return false;
    }
    size_t outLen = 0;
    psa_status_t st;
    if (encrypt) {
      st = psa_aead_encrypt(k, PSA_ALG_GCM, nonce, 12, aad, aadLen, in, inLen, out, inLen + 16, &outLen);
    } else {
      st = psa_aead_decrypt(k, PSA_ALG_GCM, nonce, 12, aad, aadLen, in, inLen, out, inLen - 16, &outLen);
    }
    psa_destroy_key(k);
    return st == PSA_SUCCESS && outLen == (encrypt ? inLen + 16 : inLen - 16);
  }

  bool k1Check(const uint8_t priv[32], const uint8_t pub[65]) override {
    mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
    if (!importKey(K1, 256, PSA_KEY_USAGE_SIGN_HASH, K1_ALG, priv, 32, &key)) return false;
    uint8_t derived[65];
    size_t len = 0;
    bool ok = psa_export_public_key(key, derived, sizeof(derived), &len) == PSA_SUCCESS && len == 65 &&
              ck::constantTimeEqual(derived, pub, 65);
    psa_destroy_key(key);
    return ok;
  }

  // For a wallet created on the device (BIP-32 derivation).
  bool k1Public(const uint8_t priv[32], uint8_t pub[65]) override {
    mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
    if (!importKey(K1, 256, PSA_KEY_USAGE_SIGN_HASH, K1_ALG, priv, 32, &key)) return false;
    size_t len = 0;
    bool ok = psa_export_public_key(key, pub, 65, &len) == PSA_SUCCESS && len == 65;
    psa_destroy_key(key);
    return ok;
  }

  bool k1Sign(const uint8_t priv[32], const uint8_t*, const uint8_t hash[32], uint8_t sig[64]) override {
    mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
    if (!importKey(K1, 256, PSA_KEY_USAGE_SIGN_HASH, K1_ALG, priv, 32, &key)) return false;
    size_t len = 0;
    bool ok = psa_sign_hash(key, K1_ALG, hash, 32, sig, 64, &len) == PSA_SUCCESS && len == 64;
    psa_destroy_key(key);
    return ok;
  }

  uint32_t nowMs() override { return millis(); }

  bool storeLoad(const char* key, uint8_t* out, size_t len) override {
    if (!prefs.isKey(key)) return false;
    if (prefs.getBytesLength(key) != len) return false;
    return prefs.getBytes(key, out, len) == len;
  }

  bool storeSave(const char* key, const uint8_t* data, size_t len) override {
    return prefs.putBytes(key, data, len) == len;
  }

  bool storeErase() override { return prefs.clear(); }

  // What the device is about to sign, decoded by the device itself. Shown
  // on the serial console (and on a display, if one is added).
  void showTransaction(const char* text) override {
    Serial.println("[ck] ================ SIGN REQUEST ================");
    Serial.printf("[ck] %s\n", text);
    Serial.println("[ck] Press BOOT to sign (hold it for a LOOKALIKE), or wait 30 s to refuse.");
  }

  bool wiredLink() override { return usbLinkActive(); }

  void sendLine(const char* line) override {
    if (usbLinkActive()) {
      // One write per line, so a log line from another task cannot land in
      // the middle of it. The app reads only lines that start with '{'.
      String msg(line);
      msg += '\n';
      Serial.write(reinterpret_cast<const uint8_t*>(msg.c_str()), msg.length());
      return;
    }
    if (!rspChar || !bleServer || bleServer.getConnectedCount() == 0) {
      Serial.println("[ck] drop reply: not connected");
      return;
    }
    // Messages are newline-terminated and split into MTU-sized notifications.
    String msg(line);
    msg += '\n';
    size_t chunk = peerMtu > 3 ? peerMtu - 3 : 20;
    if (chunk > 244) chunk = 244;
    const uint8_t* data = reinterpret_cast<const uint8_t*>(msg.c_str());
    for (size_t off = 0; off < msg.length(); off += chunk) {
      size_t n = msg.length() - off;
      if (n > chunk) n = chunk;
      rspChar.notify(data + off, n);
      if (off + n < msg.length()) delay(8);
    }
    // Never log reply contents (they are encrypted anyway).
    Serial.printf("[ck] reply sent (%u bytes)\n", (unsigned)msg.length());
  }
};

static Esp32Platform platform;
static ck::Config makeConfig() {
  ck::Config c;
  c.requireButton = CK_REQUIRE_BUTTON != 0;
  c.maxFailures = CK_MAX_FAILURES;
  return c;
}
static ck::Device device(platform, makeConfig());

// ----------------------------------------------------- radio visibility --
//
// A device that is not set up keeps the radio silent: it is paired over the
// USB cable only. A set-up device advertises only on demand (see
// CK_ADV_ON_DEMAND), each time from a fresh random address
// (CK_BLE_RANDOM_ADDRESS).

static bool bleReady = false;
static bool linkUp = false;       // a phone is connected over Bluetooth
static bool advertising = false;
static uint32_t advUntil = 0;     // set-up device: visible until then

static void newAddress() {
#if CK_BLE_RANDOM_ADDRESS
  esp_bd_addr_t a;
  if (esp_ble_gap_addr_create_static(a) == ESP_OK && esp_ble_gap_set_rand_addr(a) == ESP_OK) {
    delay(30);  // let the controller take it before advertising starts
    Serial.printf("[ck] new Bluetooth address %02X:%02X:%02X:%02X:%02X:%02X\n", a[0], a[1], a[2], a[3], a[4],
                  a[5]);
  }
#endif
}

static void startAdvertising(const char* why) {
  if (!bleReady || advertising || linkUp || usbActive || !device.provisioned()) return;
  newAddress();
  BTStatus st = BLE.startAdvertising();
  advertising = static_cast<bool>(st);
  Serial.printf("[ck] visible (%s)%s%s\n", why, st ? "" : ": ", st ? "" : st.toString());
}

static void stopAdvertising() {
  if (!advertising) return;
  BLE.stopAdvertising();
  advertising = false;
  Serial.println("[ck] hidden: press BOOT to connect");
}

// Visible for at least `ms` from now.
static void openWindow(uint32_t now, uint32_t ms, const char* why) {
  const uint32_t until = now + ms;
  if (!advertising || static_cast<int32_t>(until - advUntil) > 0) advUntil = until;
  startAdvertising(why);
}

static void updateVisibility(uint32_t now) {
  if (!bleReady || linkUp) return;
  if (usbActive) {  // one link at a time: hidden while the cable is in use
    stopAdvertising();
    return;
  }
  if (!device.provisioned()) {  // wiped or reset: silent until paired again
    if (advertising) {
      BLE.stopAdvertising();
      advertising = false;
      Serial.println("[ck] Bluetooth off: not set up (pair over the USB cable)");
    }
    return;
  }
#if CK_ADV_ON_DEMAND
  if (advertising && static_cast<int32_t>(now - advUntil) >= 0) stopAdvertising();
#else
  startAdvertising("always");
#endif
}

// For the screen: -1 not applicable, 0 hidden, > 0 ms left.
static int32_t visibleMsLeft(uint32_t now) {
#if CK_ADV_ON_DEMAND
  if (!bleReady || linkUp || usbActive || !device.provisioned()) return -1;
  if (!advertising) return 0;
  const int32_t left = static_cast<int32_t>(advUntil - now);
  return left > 0 ? left : 0;
#else
  (void)now;
  return -1;
#endif
}

// ---------------------------------------------------------------- screen --

static ck::Oled oled;
static ck::Tft tft;           // colour TFT, if configured (CK_TFT)
static ck::Canvas frame;      // what is on the panel now
static ck::Canvas nextFrame;  // what should be
static char fingerprint[24] = "";
static char bleName[32] = "";
static uint32_t lastRender = 0;
static uint32_t lastActivity = 0;
static bool panelOn = true;
static bool animating = false;  // something moves: draw at 25 frames a second

static void wakeScreen(uint32_t now) { lastActivity = now; }

// Touch panel: present and calibrated (until then it is ignored).
static ck::Touch touchPanel;
static ck::TouchCal touchCal;
static ck::TouchFilter touchFilter;
static bool touchReady = false;
static uint32_t lastTouchPoll = 0;
static int8_t pressedSide = -1;     // a touch button being held down (drawn pushed in)
static uint32_t pageShiftMs = 0;    // taps on the panel turn a payment's pages
static uint32_t lastPromptElapsed = 0;

// The Keeper's antics: rising from behind the panel at power-up, hopping
// when a signature goes out, giggling when poked, laughing when tickled
// (three quick pokes), purring when stroked, blushing in a hug (a finger
// held still on it), looking at your finger, and asking for cheese: after
// some play a crumb pops up beside it now and then; tap it to feed it.
// Play happens only on the idle screen and never answers anything.
static uint32_t riseStart = 0;
static uint32_t hopStart = 0;
static uint32_t giggleUntil = 0;
static uint32_t laughUntil = 0;
static uint32_t purrUntil = 0;
static uint32_t hugUntil = 0;
static uint32_t chompUntil = 0;
static uint32_t lastPlay = 0;       // last play on the idle screen (snacks follow it)
static uint32_t snackUntil = 0;     // a crumb is showing until then
static uint32_t nextSnack = 0;
static int8_t snackSide = -1;       // 0 left, 1 right, -1 none
static uint8_t snacks = 0;          // eaten since power-up
static uint32_t touchLookUntil = 0;
static float touchLookX = 0, touchLookY = 0;
static ck::PokeCounter pokes;
static ck::StrokeDetector stroke;
static uint8_t bubbleWord = 0;
static uint32_t fxStart = 0;        // confetti
static uint32_t lastNoticeAt = 0;

static bool happyNotice(const char* code) {
  return code != nullptr &&
         (strcmp(code, "signed") == 0 || strcmp(code, "paired") == 0 || strcmp(code, "policy_set") == 0);
}

// Pixels the Keeper is lifted by (negative: still behind the panel).
static int keeperLift(uint32_t now) {
  constexpr uint32_t RISE_MS = 900;
  if (riseStart != 0 && now - riseStart < RISE_MS) {
    // Rises with a little overshoot ("back" easing).
    const float t = (now - riseStart) / static_cast<float>(RISE_MS) - 1;
    const float e = 1 + 2.70158f * t * t * t + 1.70158f * t * t;
    return static_cast<int>(-ck::KEEPER_ROWS + (ck::KEEPER_ROWS + 6) * e);
  }
  constexpr uint32_t HOP_MS = 1000;
  if (hopStart != 0 && now - hopStart < HOP_MS) {
    // Two hops, the second smaller.
    const float t = (now - hopStart) / static_cast<float>(HOP_MS);
    return static_cast<int>(ck::KEEPER_LIFT_MAX * fabsf(sinf(t * 2 * PI)) * (1 - 0.6f * t) + 0.5f);
  }
  return 0;
}

// The Keeper on the colour screen blinks now and then and, when nothing is
// going on, glances around.
static uint32_t nextBlink = 3000, blinkEnd = 0, nextGlance = 2000;
static float glanceX = 0, glanceY = 0;

static bool before(uint32_t now, uint32_t until) { return static_cast<int32_t>(until - now) > 0; }

static void animateKeeper(uint32_t now, ck::Mood mood, int lift) {
  float lx, ly;
  ck::defaultLook(mood, lx, ly);
  if (before(now, touchLookUntil) && mood != ck::Mood::Shy && mood != ck::Mood::Thinking) {
    lx = touchLookX, ly = touchLookY;  // eyes on your finger
  } else if (snackSide >= 0 && before(now, snackUntil)) {
    lx = snackSide == 0 ? -0.85f : 0.85f, ly = 0.25f;  // eyes on the cheese
  } else if (mood == ck::Mood::Idle) {
    if (static_cast<int32_t>(now - nextGlance) >= 0) {
      static const float spots[][2] = {{0, 0}, {-0.75f, 0.15f}, {0.75f, 0.1f}, {0.35f, -0.55f}, {-0.3f, 0.65f}, {0, 0}};
      const auto& s = spots[esp_random() % (sizeof(spots) / sizeof(spots[0]))];
      glanceX = s[0], glanceY = s[1];
      nextGlance = now + 2400 + esp_random() % 1800;
    }
    lx = glanceX, ly = glanceY;
  }
  float blink = 0;
  if (mood != ck::Mood::Shy && mood != ck::Mood::Happy && mood != ck::Mood::Laugh && mood != ck::Mood::Purr) {
    if (static_cast<int32_t>(now - nextBlink) >= 0) {
      blinkEnd = now + 140;
      nextBlink = now + 2200 + esp_random() % 3600;
    }
    if (static_cast<int32_t>(blinkEnd - now) > 0) blink = 1;
  }
  tft.drawKeeper(mood, lx, ly, blink, lift);
}

// The snack game: after play on the idle screen a crumb pops up beside the
// Keeper every so often, for a few seconds. Anything else on the screen
// (a request, a message) takes it away.
static void updateSnack(uint32_t now, bool quiet, ck::Chrome& ch) {
  if (!quiet || !touchReady) {
    snackSide = -1;
    return;
  }
  if (snackSide >= 0 && !before(now, snackUntil)) {
    snackSide = -1;  // too slow: it is gone
    nextSnack = now + 5000 + esp_random() % 6000;
  }
  const bool playing = lastPlay != 0 && now - lastPlay < 60000;
  if (snackSide < 0 && playing && !before(now, nextSnack) && !before(now, hugUntil) && !before(now, chompUntil)) {
    snackSide = static_cast<int8_t>(esp_random() & 1);
    if (snackSide == 1 && ch.right != ck::Side::Empty) snackSide = 0;
    snackUntil = now + 6000;
  }
  if (snackSide == 0 && ch.left == ck::Side::Empty) ch.left = ck::Side::Snack;
  if (snackSide == 1 && ch.right == ck::Side::Empty) ch.right = ck::Side::Snack;
}

static bool snackAt(ck::Zone z, uint32_t now) {
  if (snackSide < 0 || !before(now, snackUntil)) return false;
  return z == (snackSide == 0 ? ck::Zone::Left : ck::Zone::Right);
}

static ck::UiExtras makeExtras(uint32_t now, uint32_t resetHoldLeft) {
  ck::UiExtras ex;
  ex.fingerprint = fingerprint[0] ? fingerprint : nullptr;
  ex.name = bleName[0] ? bleName : nullptr;
  ex.resetHoldMsLeft = resetHoldLeft;
  ex.visibleMsLeft = visibleMsLeft(now);
  ex.touch = touchReady;
  return ex;
}

static void updateScreen(uint32_t now, uint32_t resetHoldLeft) {
  // At most 10 frames a second, 25 while something moves.
  if (!(oled.present() || tft.present()) || now - lastRender < (animating ? ck::ANIM_MS : 100)) return;
  lastRender = now;
  if (riseStart == 0) riseStart = now;
  const ck::UiExtras ex = makeExtras(now, resetHoldLeft);
  const ck::Status st = device.status();
  // A payment's pages turn by themselves; a tap on the panel turns them now.
  ck::Status shown = st;
  if (st.prompt == ck::Prompt::Sign && st.promptElapsedMs >= lastPromptElapsed) {
    shown.promptElapsedMs += pageShiftMs;
  } else {
    pageShiftMs = 0;
  }
  lastPromptElapsed = st.prompt == ck::Prompt::Sign ? st.promptElapsedMs : 0;
  ck::renderScreen(shown, ex, nextFrame);
  const ck::Mood mood = ck::moodFor(st, ex);
  if (nextFrame != frame) {
    frame = nextFrame;
    oled.draw(frame);
    lastActivity = now;
  }
  // A new happy outcome (signed, paired, rule changed): confetti and a hop.
  if (st.notice != nullptr && st.noticeAgeMs < ck::NOTICE_MS) {
    const uint32_t at = now - st.noticeAgeMs;
    if (at - lastNoticeAt > 50 && happyNotice(st.notice) && st.noticeAgeMs < 1000) fxStart = hopStart = now;
    lastNoticeAt = at;
  }
  if (tft.present() && panelOn) {
    tft.drawFrame(frame, mood);  // also recolours it when the mood changes
    ck::Chrome ch = ck::chromeFor(st, ex, touchReady);
    ch.frame = static_cast<uint16_t>(now / ck::ANIM_MS);
    ch.pressed = pressedSide;
    if (fxStart != 0 && now - fxStart < ck::FX_FRAMES * ck::ANIM_MS) {
      ch.fx = static_cast<uint16_t>((now - fxStart) / ck::ANIM_MS + 1);
    }
    ck::Mood face = mood;
    const bool quiet = st.prompt == ck::Prompt::None && !(st.notice != nullptr && st.noticeAgeMs < ck::NOTICE_MS);
    updateSnack(now, quiet, ch);
    if (quiet && before(now, hugUntil)) {
      ch.left = ck::Side::Hearts;
      ch.right = ck::Side::Bubble;  // "Aww, hug!"
      ch.bubble = ck::BUBBLE_HUG;
      face = ck::Mood::Purr;
    } else if (quiet && before(now, purrUntil)) {
      ch.right = ck::Side::Hearts;
      face = ck::Mood::Purr;
    } else if (quiet && before(now, chompUntil)) {
      ch.right = ck::Side::Bubble;  // "Nom nom!"
      ch.bubble = bubbleWord;
      face = ck::Mood::Happy;
    } else if (quiet && before(now, giggleUntil)) {
      ch.right = ck::Side::Bubble;  // "Hehe!"
      ch.bubble = bubbleWord;
      face = before(now, laughUntil) ? ck::Mood::Laugh : ck::Mood::Happy;
    }
    tft.drawChrome(ch);
    const int lift = keeperLift(now);
    animateKeeper(now, face, lift);
    animating = lift != 0 || ch.fx != 0 || pressedSide >= 0 || ck::sideAnimates(ch, false) ||
                ck::sideAnimates(ch, true) || ch.holdPct > 0 || (riseStart != 0 && now - riseStart < 1000);
  }
  // Nothing new for a while: switch the panel off (OLEDs burn in; a TFT
  // only saves power).
  const uint32_t saver = tft.present() ? CK_TFT_SCREEN_SAVER_MS : CK_SCREEN_SAVER_MS;
  bool sleep = ck::screenIsIdle(st, ex) && now - lastActivity > saver;
  if (sleep == panelOn) {
    panelOn = !sleep;
    oled.power(panelOn);
    tft.power(panelOn);
  }
}

// ----------------------------------------------- BLE -> main loop events --
//
// BLE callbacks run on the Bluetooth task. They only copy data into a queue;
// all protocol work happens on the Arduino loop task, so the core is never
// entered concurrently.

static QueueHandle_t events = nullptr;
static portMUX_TYPE rxMux = portMUX_INITIALIZER_UNLOCKED;
static char rxBuf[ck::MAX_LINE + 1];
static size_t rxLen = 0;
static bool rxOverflow = false;
static volatile uint32_t rxLastMs = 0;

// Scratch events: one per task, so nothing big lives on the (small) stack
// of the Bluetooth task and the two tasks never share a buffer.
static Event bleScratch;   // only used from the Bluetooth task
static Event loopScratch;  // only used from the Arduino loop task

static void postEvent(Event& ev, uint8_t type) {
  ev.type = type;
  ev.len = 0;
  ev.data[0] = 0;
  xQueueSend(events, &ev, pdMS_TO_TICKS(50));
}

// Takes the buffered bytes as one line (called on the newline, or after a
// short idle gap so hand-typed commands from generic BLE apps also work).
static void flushRxLine(Event& ev) {
  portENTER_CRITICAL(&rxMux);
  bool overflow = rxOverflow;
  size_t len = overflow ? 0 : rxLen;
  memcpy(ev.data, rxBuf, len);
  rxLen = 0;
  rxOverflow = false;
  portEXIT_CRITICAL(&rxMux);
  ev.data[len] = 0;
  ev.type = EV_LINE;
  ev.len = overflow ? ck::MAX_LINE + 1 : len;  // core answers "too_long"
  if (overflow || len > 0) xQueueSend(events, &ev, pdMS_TO_TICKS(50));
}

// Runs on the BLE stack task: only copies bytes into the line buffer.
static void onCommandBytes(const uint8_t* data, size_t len) {
  for (size_t i = 0; i < len; i++) {
    char c = (char)data[i];
    if (c == '\n' || c == '\r') {
      flushRxLine(bleScratch);
      continue;
    }
    portENTER_CRITICAL(&rxMux);
    if (rxLen < ck::MAX_LINE) {
      rxBuf[rxLen++] = c;
    } else {
      rxOverflow = true;
    }
    portEXIT_CRITICAL(&rxMux);
  }
  rxLastMs = millis();
}

// -------------------------------------------------------------- USB link --
//
// The same protocol over the USB cable (Chrome's Web Serial): for computers
// without Bluetooth, and with the radio silent. The serial console carries
// the device's logs too, so the app reads only lines that start with '{'.
// The link starts with the first such line, if no phone is connected over
// Bluetooth (one link at a time; advertising stops while it lasts), and ends
// after CK_USB_IDLE_MS without a line. Two link-level lines never reach the
// core: {"link":"ping"} (answered {"link":"pong"}, the app's keepalive and
// its check that a CheeseKeeper is on the port) and {"link":"close"}.
// Everything else is the protocol as over Bluetooth: sealed and paired.

static char usbBuf[ck::MAX_LINE + 1];
static size_t usbLen = 0;
static bool usbOverflow = false;
static uint32_t usbLastMs = 0;

static void usbRaw(const char* s) { Serial.write(reinterpret_cast<const uint8_t*>(s), strlen(s)); }

static void endUsb(const char* why) {
  if (!usbActive) return;
  usbActive = false;
  Serial.printf("[ck] USB link ended (%s)\n", why);
  device.onDisconnect();
  openWindow(millis(), CK_ADV_AFTER_DISCONNECT_MS, "after USB link");
}

static void usbLine(uint32_t now) {
  const bool overflow = usbOverflow;
  const size_t len = usbLen;
  usbLen = 0;
  usbOverflow = false;
  if (!overflow && (len == 0 || usbBuf[0] != '{')) return;  // a typed key, noise
  usbBuf[overflow ? 0 : len] = 0;
  if (!overflow && strcmp(usbBuf, "{\"link\":\"close\"}") == 0) {
    endUsb("closed by the app");
    return;
  }
  if (linkUp) {  // a phone is connected over Bluetooth
    usbRaw("{\"link\":\"busy\"}\n");
    return;
  }
  if (!usbActive) {
    usbActive = true;
    stopAdvertising();
    Serial.println("[ck] USB link started");
    device.onConnect();
  }
  usbLastMs = now;
  if (!overflow && strcmp(usbBuf, "{\"link\":\"ping\"}") == 0) {
    usbRaw("{\"link\":\"pong\"}\n");
    return;
  }
  Serial.printf("[ck] USB request (%u bytes)\n", (unsigned)(overflow ? ck::MAX_LINE + 1 : len));
  device.handleLine(usbBuf, overflow ? ck::MAX_LINE + 1 : len);  // core answers "too_long"
}

static void pollUsb(uint32_t now) {
  int budget = 2048;  // bytes per loop pass; the rest waits in the RX buffer
  while (budget-- > 0 && Serial.available() > 0) {
    const int c = Serial.read();
    if (c < 0) break;
    if (c == '\n' || c == '\r') {
      if (usbLen > 0 || usbOverflow) usbLine(now);
      continue;
    }
    if (usbLen < ck::MAX_LINE) {
      usbBuf[usbLen++] = static_cast<char>(c);
    } else {
      usbOverflow = true;
    }
  }
  if (usbActive && now - usbLastMs > CK_USB_IDLE_MS) endUsb("idle");
}

// ------------------------------------------------------- LED and button --

static void ledWrite(bool on) { digitalWrite(CK_LED_PIN, (on == (CK_LED_ACTIVE_HIGH != 0)) ? HIGH : LOW); }

static void updateLed(uint32_t now, bool resetHold) {
  if (resetHold) {  // user is holding the button towards a factory reset
    ledWrite(true);
    return;
  }
  bool on = false;
  switch (device.ledMode()) {
    case ck::LedMode::Advertising:  // short heartbeat blink every 2 s
      on = (now % 2000) < 80;
      break;
    case ck::LedMode::Connected:  // slow steady blink
      on = (now % 1000) < 500;
      break;
    case ck::LedMode::AwaitingButton:  // fast blink: "press me"
      on = (now % 200) < 100;
      break;
    case ck::LedMode::LockedOut:  // triple flash every 2 s
      on = (now % 2000) < 600 && ((now % 200) < 100);
      break;
    case ck::LedMode::Fault:  // rapid flicker forever
      on = (now % 100) < 50;
      break;
  }
  ledWrite(on);
}

static void flashLed(int times, int ms) {
  for (int i = 0; i < times; i++) {
    ledWrite(true);
    delay(ms);
    ledWrite(false);
    delay(ms);
  }
}

struct ButtonState {
  bool rawPressed = false;
  bool stablePressed = false;
  uint32_t rawChangedAt = 0;
  uint32_t pressedAt = 0;
  bool consumed = false;
};
static ButtonState button;

// Returns true while the user is holding towards a factory reset.
static bool pollButton(uint32_t now) {
  bool raw = digitalRead(CK_BUTTON_PIN) == LOW;
  if (raw != button.rawPressed) {
    button.rawPressed = raw;
    button.rawChangedAt = now;
  }
  if (now - button.rawChangedAt < 30 || raw == button.stablePressed) {
    return button.stablePressed && !button.consumed && now - button.pressedAt > 1500;
  }
  button.stablePressed = raw;
  if (raw) {  // pressed
    button.pressedAt = now;
    button.consumed = false;
    wakeScreen(now);
    if (!linkUp) openWindow(now, CK_ADV_WINDOW_MS, "BOOT pressed");
    if (device.wantsButton()) {
      // A request waiting for the button: a press confirms it (a lookalike or
      // high-fee payment needs it held; the core completes it). A new
      // wallet's phrase: BOOT turns the page (never log the words). The
      // receive address: BOOT puts it away. Either way this press is not a
      // factory-reset hold.
      const bool pending = device.ledMode() == ck::LedMode::AwaitingButton;
      const bool creating = device.creating();
      device.onButtonPress();
      Serial.println(pending ? (device.holding() ? "[ck] button: holding (lookalike payee or high fee)"
                                                 : "[ck] button: confirmed")
                             : (creating ? "[ck] button: next page" : "[ck] button: done"));
      button.consumed = true;
    }
  } else {  // released
    if (device.holding()) Serial.println("[ck] button: released early, not signed");
    device.onButtonRelease();
  }
  return false;
}

// The phone shows the same fingerprint (SHA-256 of the identity key, first
// 8 bytes) during setup and in Settings: comparing them proves the phone is
// paired with this very device. Shown on the screen and the serial console.
static void printFingerprint() {
  uint8_t h[32];
  size_t hl = 0;
  if (psa_hash_compute(PSA_ALG_SHA_256, device.identityPub(), ck::PUB_LEN, h, sizeof(h), &hl) !=
      PSA_SUCCESS) {
    fingerprint[0] = 0;
    return;
  }
  snprintf(fingerprint, sizeof(fingerprint), "%02X%02X-%02X%02X-%02X%02X-%02X%02X", h[0], h[1],
           h[2], h[3], h[4], h[5], h[6], h[7]);
  Serial.printf("[ck] device fingerprint %s\n", fingerprint);
}

static void checkFactoryReset(uint32_t now) {
  if (!button.stablePressed || button.consumed) return;
  if (now - button.pressedAt < CK_FACTORY_RESET_HOLD_MS) return;
  button.consumed = true;
  Serial.println("[ck] button held: FACTORY RESET");
  device.factoryReset();
  device.note("erased");
  printFingerprint();  // a reset device has a new identity
  flashLed(10, 60);
  if (bleServer) {
    for (const BLEConnInfo& c : bleServer.getConnections()) bleServer.disconnect(c.getHandle());
  }
  endUsb("factory reset");
}

// ---------------------------------------------------------------- touch --
//
// The touch panel answers like the BOOT button, with two differences that
// make an accidental touch harmless: a tap counts when the finger comes up
// inside the same button it went down on, and only once the request has
// been on the screen for CK_TOUCH_ARM_MS. Holding OK for a lookalike or a
// high fee is the same 5 s hold as on BOOT; sliding off or letting go stops
// it. The factory reset stays on BOOT only.

static struct {
  bool active;
  bool swallow;   // it only woke the screen
  ck::Zone zone;
  ck::Side side;  // the button it went down on
  uint32_t downAt;
  bool holding;   // holding OK for a lookalike / high fee
  bool petting;   // stroking the Keeper
  bool hugged;    // a finger held still on the Keeper
  bool swipeable; // the recovery phrase: a swipe turns its pages
  int8_t pick;    // the quiz: the candidate it went down on (-1 none)
  int downX, downY, lastX, lastY;
} tp = {};

static bool touchButton(ck::Side s) { return s != ck::Side::Empty && s <= ck::Side::Words; }

static ck::Side sideAt(const ck::Chrome& ch, ck::Zone z) {
  return z == ck::Zone::Left ? ch.left : z == ck::Zone::Right ? ch.right : ck::Side::Empty;
}

static bool armed(const ck::Status& st) { return st.promptElapsedMs >= CK_TOUCH_ARM_MS; }

static void lookAtTouch(int x, int y, uint32_t now) {
  ck::keeperLookAt(x, y, 0, touchLookX, touchLookY);
  touchLookUntil = now + 2500;
}

static void onTouchDown(int x, int y, uint32_t now) {
  const bool wasOff = !panelOn;
  wakeScreen(now);
  lookAtTouch(x, y, now);
  stroke.start(x);
  tp = {};
  tp.active = true;
  tp.downAt = now;
  tp.downX = tp.lastX = x;
  tp.downY = tp.lastY = y;
  tp.pick = -1;
  if (wasOff) {  // the first touch only wakes the screen
    tp.swallow = true;
    return;
  }
  tp.zone = ck::zoneAt(x, y);
  const ck::Status st = device.status();
  const ck::Chrome ch = ck::chromeFor(st, makeExtras(now, 0), true);
  tp.side = sideAt(ch, tp.zone);
  tp.swipeable = st.prompt == ck::Prompt::Backup;
  if (st.prompt == ck::Prompt::Check) tp.pick = static_cast<int8_t>(ck::checkChoiceAt(x, y));
  if (touchButton(tp.side)) pressedSide = tp.zone == ck::Zone::Left ? 0 : 1;
  if (tp.side == ck::Side::Hold && armed(st)) {
    device.onButtonPress();
    tp.holding = true;
    Serial.println("[ck] touch: holding OK (lookalike payee or high fee)");
  }
}

static void onTouchMove(int x, int y, uint32_t now) {
  lookAtTouch(x, y, now);
  if (!tp.active || tp.swallow) return;
  tp.lastX = x;
  tp.lastY = y;
  if (tp.swipeable) {  // a swipe may cross the whole screen
    if (ck::zoneAt(x, y) != tp.zone) pressedSide = -1;
    return;
  }
  if (tp.zone == ck::Zone::Keeper) {
    // Back and forth across the Keeper: it purrs (only on the idle screen).
    if (stroke.move(x) && device.status().prompt == ck::Prompt::None) {
      if (!tp.petting) Serial.println("[ck] touch: purr");
      tp.petting = true;
      purrUntil = now + 1500;
      lastPlay = now;
    }
    return;
  }
  if (ck::zoneAt(x, y) == tp.zone) return;
  // Slid off the button: nothing happens.
  if (tp.holding) {
    device.onButtonRelease();
    Serial.println("[ck] touch: slid off, not signed");
  }
  tp.active = false;
  tp.holding = false;
  pressedSide = -1;
}

static void onTouchUp(int x, int y, uint32_t now) {
  pressedSide = -1;
  if (!tp.active) return;
  tp.active = false;
  if (tp.swallow) return;
  if (tp.holding) {
    tp.holding = false;
    if (device.holding()) Serial.println("[ck] touch: let go early, not signed");
    device.onButtonRelease();
    return;
  }
  if (tp.hugged) return;  // the hug was the answer
  if (tp.swipeable && device.status().prompt == ck::Prompt::Backup) {
    const int sw = ck::swipeOf(tp.downX, tp.downY, x, y);
    if (sw < 0) {
      Serial.println("[ck] touch: swipe, next words");
      device.onButtonPress();
      return;
    }
    if (sw > 0) {
      Serial.println("[ck] touch: swipe, previous words");
      device.pageBack();
      return;
    }
  }
  const ck::Zone zone = ck::zoneAt(x, y);
  if (zone != tp.zone) return;
  const ck::Status st = device.status();
  if (st.prompt == ck::Prompt::Check && tp.pick >= 0 && ck::checkChoiceAt(x, y) == tp.pick) {
    // The quiz answered on the device: the phone learns nothing about it.
    switch (device.answerOnScreen(static_cast<uint8_t>(tp.pick))) {
      case 0:
        Serial.println("[ck] touch: quiz answer right");
        hopStart = now;
        break;
      case 1: Serial.println("[ck] touch: quiz answer wrong: the quiz starts over"); break;
      case 2: Serial.println("[ck] touch: third wrong answer: the words are thrown away"); break;
      default: break;
    }
    return;
  }
  if (st.prompt == ck::Prompt::None && snackAt(zone, now)) {
    snacks++;
    snackSide = -1;
    chompUntil = now + 1600;
    hopStart = now;
    lastPlay = now;
    bubbleWord = static_cast<uint8_t>(ck::BUBBLE_NOM + snacks % 3);
    nextSnack = now + 7000 + esp_random() % 9000;
    Serial.printf("[ck] touch: fed the Keeper (snack %u)\n", static_cast<unsigned>(snacks));
    return;
  }
  const ck::Chrome ch = ck::chromeFor(st, makeExtras(now, 0), true);
  const ck::Side side = sideAt(ch, zone);
  if (side != tp.side) return;  // the screen changed under the finger
  switch (side) {
    case ck::Side::No:
      if (!armed(st)) return;
      Serial.println("[ck] touch: NO");
      device.refuse();
      return;
    case ck::Side::Ok:
    case ck::Side::Sign:
    case ck::Side::Pair:
    case ck::Side::Erase:
      if (!armed(st)) {
        Serial.println("[ck] touch: too soon, read the screen first");
        return;
      }
      Serial.println("[ck] touch: confirmed");
      device.onButtonPress();
      return;
    case ck::Side::Done:
    case ck::Side::Next:
    case ck::Side::Words:
      device.onButtonPress();
      return;
    case ck::Side::Hold:
      return;  // a tap is not a hold
    default:
      break;
  }
  if (st.prompt == ck::Prompt::Sign && zone == ck::Zone::Panel) {
    // Next page now.
    const uint32_t e = st.promptElapsedMs + pageShiftMs;
    pageShiftMs += ck::PAGE_MS - (e % ck::PAGE_MS);
    return;
  }
  if (st.prompt != ck::Prompt::None) return;
  if (zone == ck::Zone::Keeper) {
    if (tp.petting) return;  // that was a stroke, not a poke
    hopStart = now;
    lastPlay = now;
    if (pokes.poke(now)) {  // tickled: it laughs
      laughUntil = giggleUntil = now + 2000;
      bubbleWord = ck::BUBBLE_TICKLE;  // "Hehe! Tickly"
    } else {  // poked: it giggles
      giggleUntil = now + 1800;
      bubbleWord = static_cast<uint8_t>(esp_random() % 8);  // the greetings
    }
    if (lastPlay != 0 && snacks == 0 && nextSnack == 0) nextSnack = now + 4000;  // the first crumb comes soon
    return;
  }
  // Anywhere else on the idle screen: like a short BOOT press.
  if (!linkUp && !usbActive) openWindow(now, CK_ADV_WINDOW_MS, "screen tapped");
}

static void pollTouch(uint32_t now) {
  if (!touchReady || now - lastTouchPoll < ck::TOUCH_POLL_MS) return;
  lastTouchPoll = now;
  int rx = 0, ry = 0, z = 0, x = 0, y = 0;
  bool pressed = touchPanel.read(rx, ry, z);
  if (pressed) {
    ck::mapTouch(touchCal, rx, ry, x, y);
    if (x < -20 || y < -20 || x > ck::TFT_W + 20 || y > ck::TFT_H + 20) pressed = false;
  }
  const ck::TouchEvent ev = touchFilter.feed(pressed, x, y);
  switch (ev.type) {
    case ck::TouchEvent::Down: onTouchDown(ev.x, ev.y, now); break;
    case ck::TouchEvent::Move: onTouchMove(ev.x, ev.y, now); break;
    case ck::TouchEvent::Up: onTouchUp(ev.x, ev.y, now); break;
    default: break;
  }
  // A finger held still on the Keeper on the idle screen: a hug.
  if (tp.active && !tp.swallow && !tp.hugged && !tp.petting && tp.zone == ck::Zone::Keeper &&
      now - tp.downAt >= ck::HUG_MS && abs(tp.lastX - tp.downX) < 14 && abs(tp.lastY - tp.downY) < 14 &&
      device.status().prompt == ck::Prompt::None) {
    tp.hugged = true;
    hugUntil = now + 2600;
    lastPlay = now;
    Serial.println("[ck] touch: hug");
  }
}

// Calibration: kept in its own storage namespace, so a factory reset (which
// clears the wallet's) does not ask for it again.
static Preferences touchPrefs;
static const uint32_t TOUCH_CAL_MAGIC = 0x43414c31;  // "CAL1"

static bool loadTouchCal() {
  uint8_t blob[4 + sizeof(float) * 6];
  if (touchPrefs.getBytes("cal", blob, sizeof(blob)) != sizeof(blob)) return false;
  uint32_t magic;
  memcpy(&magic, blob, 4);
  if (magic != TOUCH_CAL_MAGIC) return false;
  float v[6];
  memcpy(v, blob + 4, sizeof(v));
  touchCal.a = v[0], touchCal.b = v[1], touchCal.c = v[2], touchCal.d = v[3], touchCal.e = v[4], touchCal.f = v[5];
  touchCal.valid = true;
  return true;
}

static void saveTouchCal() {
  uint8_t blob[4 + sizeof(float) * 6];
  const float v[6] = {touchCal.a, touchCal.b, touchCal.c, touchCal.d, touchCal.e, touchCal.f};
  memcpy(blob, &TOUCH_CAL_MAGIC, 4);
  memcpy(blob + 4, v, sizeof(v));
  touchPrefs.putBytes("cal", blob, sizeof(blob));
}

// Waits for one firm tap and returns where it was (raw), averaged while the
// finger rests. False if nobody tapped within timeoutMs.
static bool waitTap(int& rx, int& ry, uint32_t timeoutMs) {
  const uint32_t start = millis();
  int x, y, z;
  // First the finger must be up.
  uint32_t upSince = millis();
  while (millis() - upSince < 150) {
    if (touchPanel.read(x, y, z)) upSince = millis();
    if (millis() - start > timeoutMs) return false;
    delay(5);
  }
  long sx = 0, sy = 0;
  int n = 0, misses = 0;
  uint32_t firstAt = 0;
  while (true) {
    if (touchPanel.read(x, y, z)) {
      misses = 0;
      if (firstAt == 0) firstAt = millis();
      if (millis() - firstAt > 40) {  // skip the first moments of contact
        sx += x, sy += y, n++;
      }
    } else if (firstAt != 0 && ++misses >= 4) {
      break;  // released
    }
    if (firstAt == 0 && millis() - start > timeoutMs) return false;
    delay(5);
  }
  if (n < 3) return false;
  rx = static_cast<int>(sx / n);
  ry = static_cast<int>(sy / n);
  return true;
}

static void calibrationText(const char* title, const char* line1, const char* line2) {
  tft.fill(ck::TFT_CELLAR);
  tft.text(ck::TFT_W / 2, 84, title, ck::TFT_CHEDDAR, ck::TFT_CELLAR, 3);
  tft.text(ck::TFT_W / 2, 124, line1, ck::TFT_BRIE, ck::TFT_CELLAR, 1);
  tft.text(ck::TFT_W / 2, 138, line2, ck::TFT_BRIE, ck::TFT_CELLAR, 1);
}

// Three crosses, then a fourth to check the result. Returns true when the
// panel is calibrated.
static bool calibrateTouch() {
  Serial.println("[ck] touch calibration: tap the crosses on the screen");
  for (int attempt = 0; attempt < 3; attempt++) {
    calibrationText("TOUCH SETUP", "Tap the middle of each cross,", "a fingernail or a stylus works best.");
    int raw[ck::TOUCH_CAL_POINTS][2];
    bool ok = true;
    for (int i = 0; i < ck::TOUCH_CAL_POINTS && ok; i++) {
      const int x = ck::TOUCH_CAL_XY[i][0], y = ck::TOUCH_CAL_XY[i][1];
      tft.target(x, y, ck::TFT_CHEDDAR);
      ok = waitTap(raw[i][0], raw[i][1], attempt == 0 && i == 0 ? 20000 : 30000);
      tft.target(x, y, ck::TFT_CHIVE);
      delay(150);
      tft.rect(x - 12, y - 12, 25, 25, ck::TFT_CELLAR);
    }
    if (!ok) {
      // Not asked again at every start: touch the screen while the device
      // starts to calibrate.
      touchPrefs.putBool("skip", true);
      Serial.println("[ck] touch calibration skipped (no tap): touch off; touch the screen at start-up to set it up");
      calibrationText("NO TOUCH?", "No tap, so touch stays off. BOOT works.", "Hold the screen at power-up to set it up.");
      delay(2500);
      return false;
    }
    ck::TouchCal cal;
    if (ck::solveTouchCal(raw, cal)) {
      calibrationText("ONE MORE", "Tap this last cross", "to check.");
      tft.target(ck::TOUCH_CHECK_XY[0], ck::TOUCH_CHECK_XY[1], ck::TFT_CHEDDAR);
      int rx, ry, x, y;
      if (waitTap(rx, ry, 30000)) {
        ck::mapTouch(cal, rx, ry, x, y);
        const int dx = x - ck::TOUCH_CHECK_XY[0], dy = y - ck::TOUCH_CHECK_XY[1];
        if (dx * dx + dy * dy <= ck::TOUCH_CHECK_TOLERANCE * ck::TOUCH_CHECK_TOLERANCE) {
          touchCal = cal;
          saveTouchCal();
          touchPrefs.remove("skip");
          Serial.printf("[ck] touch calibrated (check tap %d px off)\n", static_cast<int>(sqrtf(dx * dx + dy * dy)));
          calibrationText("THANKS!", "Touch is ready: tap NO or OK", "on the screen, or use BOOT.");
          delay(1500);
          return true;
        }
        Serial.printf("[ck] touch check tap %d,%d px off: again\n", dx, dy);
      }
    }
    calibrationText("ONCE MORE", "That did not line up.", "Let's try again, nice and slow.");
    delay(1500);
  }
  return false;
}

// Finds the touch panel; calibrates it the first time (or when the screen is
// touched while the device starts).
static void startTouch() {
#if CK_TOUCH
  if (!tft.present()) return;
  const ck::Touch::Pins pins{CK_TOUCH_CLK, CK_TOUCH_CS, CK_TOUCH_DIN, CK_TOUCH_DOUT, CK_TOUCH_IRQ};
  if (!touchPanel.begin(pins)) {
    const int z1 = touchPanel.probeZ1(), z2 = touchPanel.probeZ2();
    Serial.println("[ck] no touch panel answered (optional: see firmware/README.md for the 5 wires)");
    Serial.printf("[ck]   T_DO read %d / %d: %s; T_IRQ (pin %d) is %s\n", z1, z2,
                  z1 == 8191 && z2 == 8191 ? "no reply (check T_CS, T_CLK, T_DIN, T_DO and that T_DIN/T_DO are not swapped)"
                  : z1 == 0 && z2 == 0     ? "T_DO held low (check the T_DO wire)"
                                           : "garbled reply (loose wire or a long one?)",
                  CK_TOUCH_IRQ, CK_TOUCH_IRQ < 0 ? "not used" : digitalRead(CK_TOUCH_IRQ) ? "high" : "low (touched?)");
    return;
  }
  touchPrefs.begin("ck-touch", false);
  int x, y, z;
  bool held = false;
  for (int i = 0; i < 6 && !held; i++) {
    held = touchPanel.read(x, y, z);
    delay(10);
  }
  const bool have = loadTouchCal();
  const bool skipped = touchPrefs.getBool("skip", false);
  Serial.printf("[ck] touch panel found (T_CLK %d, T_CS %d, T_DIN %d, T_DO %d, T_IRQ %d)%s\n", CK_TOUCH_CLK,
                CK_TOUCH_CS, CK_TOUCH_DIN, CK_TOUCH_DOUT, CK_TOUCH_IRQ,
                held ? ": held at start-up, calibrating"
                     : (have ? ", calibrated" : (skipped ? ", off (hold the screen at start-up to set it up)"
                                                         : ", not calibrated yet")));
  if (!held && (have || skipped)) {
    touchReady = have;
    return;
  }
  touchReady = calibrateTouch() || (have && touchCal.valid);
  tft.redrawAll();
#endif
}

// ----------------------------------------------------------------- setup --

static bool startBle(const char* name) {
  BLE.setMTU(247);  // must be set before begin()
  BTStatus st = BLE.begin(name);
  if (!st) {
    Serial.printf("[ck] BLE.begin failed: %s\n", st.toString());
    return false;
  }
  bleServer = BLE.createServer();
  if (!bleServer) {
    Serial.println("[ck] BLE createServer failed");
    return false;
  }
  bleServer.onConnect([](BLEServer&, const BLEConnInfo& conn) {
    uint16_t mtu = conn.getMTU();
    peerMtu = mtu >= 23 ? mtu : 23;
    postEvent(bleScratch, EV_CONNECT);
  });
  bleServer.onDisconnect([](BLEServer&, const BLEConnInfo&, uint8_t) { postEvent(bleScratch, EV_DISCONNECT); });
  bleServer.onMtuChanged([](BLEServer&, const BLEConnInfo&, uint16_t mtu) { peerMtu = mtu; });
  // Advertising after a disconnect is ours to restart (new address, time
  // window): see openWindow.
  bleServer.advertiseOnDisconnect(false);

  BLEService service = bleServer.createService(BLEUUID(CK_SERVICE_UUID));
  // Notify characteristics get their CCCD (0x2902) descriptor automatically.
  // Notify-only: replies are pushed, never readable (core 4.x rejects a read
  // permission without the READ property).
  rspChar = service.createCharacteristic(BLEUUID(CK_RSP_CHAR_UUID), BLEProperty::Notify, BLEPermission::None);
  cmdChar = service.createCharacteristic(BLEUUID(CK_CMD_CHAR_UUID), BLEProperty::Write | BLEProperty::WriteNR,
                                         BLEPermission::WriteOpen);
  if (!rspChar || !cmdChar) {
    Serial.println("[ck] BLE characteristic setup failed");
    return false;
  }
  cmdChar.onWrite([](BLECharacteristic& chr, const BLEConnInfo&) {
    size_t len = 0;
    const uint8_t* data = chr.getValue(&len);
    if (data != nullptr) onCommandBytes(data, len);
  });
  st = bleServer.start();
  if (!st) {
    Serial.printf("[ck] BLE server start failed: %s\n", st.toString());
    return false;
  }

  BLEAdvertising adv = BLE.getAdvertising();
  adv.addServiceUUID(BLEUUID(CK_SERVICE_UUID));
  adv.setName(name);
  adv.setScanResponse(true);
  adv.setMinPreferred(0x06);
  adv.setMaxPreferred(0x12);
  return true;
}

void setup() {
  Serial.setRxBufferSize(CK_USB_RX_BUFFER);  // must precede begin(): sealed lines are long
  Serial.begin(115200);
  delay(200);
  Serial.println();
  Serial.println("=== CheeseKeeper firmware " CK_FW_VERSION " ===");

  pinMode(CK_LED_PIN, OUTPUT);
  ledWrite(false);
  pinMode(CK_BUTTON_PIN, INPUT_PULLUP);

  if (psa_crypto_init() != PSA_SUCCESS) {  // must precede any crypto (self-test)
    Serial.println("[ck] psa_crypto_init failed");
  }
  events = xQueueCreate(6, sizeof(Event));
  prefs.begin("cheesekeeper", false);

  uint8_t mac[6] = {0};
  esp_read_mac(mac, ESP_MAC_BT);
  char* name = bleName;
  snprintf(bleName, sizeof(bleName), "%s%02X%02X", CK_NAME_PREFIX, mac[4], mac[5]);

#if CK_DISPLAY
  if (oled.begin(CK_OLED_SDA, CK_OLED_SCL, CK_OLED_SH1106 != 0, CK_OLED_ROTATE != 0)) {
    Serial.printf("[ck] screen found (SDA %d, SCL %d)\n", CK_OLED_SDA, CK_OLED_SCL);
  }
#if CK_TFT
  if (!oled.present()) {
    const ck::Tft::Pins pins{CK_TFT_SCK, CK_TFT_MOSI, CK_TFT_CS, CK_TFT_DC, CK_TFT_RST, CK_TFT_LED};
    tft.begin(pins, CK_TFT_ROTATION, CK_TFT_INVERT != 0, CK_TFT_SPI_HZ);
    Serial.printf("[ck] colour screen enabled (ILI9341: SCK %d, MOSI %d, CS %d, DC %d, RST %d, LED %d)\n",
                  CK_TFT_SCK, CK_TFT_MOSI, CK_TFT_CS, CK_TFT_DC, CK_TFT_RST, CK_TFT_LED);
  }
#endif
  if (!oled.present() && !tft.present()) Serial.println("[ck] no screen (optional)");
#endif
  device.setDisplay(oled.present() || tft.present());

  // Bring the radio up first: the hardware RNG is only a true RNG while
  // Bluetooth or Wi-Fi is running.
  bool bleOk = startBle(name);

  if (!device.begin()) {
    Serial.println("[ck] SELF-TEST FAILED - refusing to operate");
    return;  // never advertise; LED shows the fault pattern
  }
  Serial.printf("[ck] self-test ok; provisioned=%s failures=%u\n",
                device.provisioned() ? "yes" : "no", (unsigned)device.failures());
  printFingerprint();
#ifdef CK_BENCH_SEED
  // Bench build only (-DCK_BENCH_SEED): how long creating a wallet takes on
  // this chip, with the public BIP-39 test phrase "abandon ... about".
  {
    uint8_t ent[16] = {0}, seed[ck::SEED_LEN];
    uint16_t words[ck::MNEMONIC_WORDS];
    ck::bip39FromEntropy(ent, words);
    uint32_t t0 = millis();
    ck::bip39Seed(words, seed);
    uint32_t t1 = millis();
    ck::EthAccount a;
    bool ok = ck::deriveEthAccount(platform, seed, a);
    uint32_t t2 = millis();
    Serial.printf("[bench] BIP-39 seed %lu ms, BIP-32 path %lu ms, ok=%d, key %02x%02x.. (want 1ab4..)\n",
                  (unsigned long)(t1 - t0), (unsigned long)(t2 - t1), ok, a.priv[0], a.priv[1]);
  }
#endif
  startTouch();  // before Bluetooth: works over USB too
  device.setTouch(touchReady);

  if (!bleOk) {
    Serial.println("[ck] Bluetooth unavailable - check the board has BLE");
    return;
  }
  BLE.setPower(CK_BLE_TX_DBM);
#if CK_BLE_RANDOM_ADDRESS
  BTStatus addr = BLE.setOwnAddressType(BTAddress::Type::Random);
  if (!addr) Serial.printf("[ck] random address unavailable (%s)\n", addr.toString());
#endif
  bleReady = true;
  Serial.printf("[ck] Bluetooth name %s, transmit power %d dBm\n", name, CK_BLE_TX_DBM);
  if (device.provisioned()) {
    openWindow(millis(), CK_ADV_WINDOW_MS, "power-up");
  } else {
    Serial.println("[ck] not set up: Bluetooth stays off. Pair it over the USB cable.");
  }
  flashLed(3, 120);
}

// ------------------------------------------------------------------ loop --

void loop() {
  uint32_t now = millis();

  static Event ev;
  while (events != nullptr && xQueueReceive(events, &ev, 0) == pdTRUE) {
    switch (ev.type) {
      case EV_CONNECT:
        if (usbActive) {  // the USB link has the device: one link at a time
          Serial.println("[ck] Bluetooth connection refused: the USB link is in use");
          for (const BLEConnInfo& c : bleServer.getConnections()) bleServer.disconnect(c.getHandle());
          break;
        }
        if (!device.provisioned()) {  // pairing happens over the cable only
          Serial.println("[ck] Bluetooth connection refused: not set up (pair over the USB cable)");
          for (const BLEConnInfo& c : bleServer.getConnections()) bleServer.disconnect(c.getHandle());
          break;
        }
        Serial.println("[ck] phone connected");
        linkUp = true;
        advertising = false;  // the controller stops advertising on a connection
        device.onConnect();
        break;
      case EV_DISCONNECT:
        if (!linkUp) break;  // a refused connection (see EV_CONNECT)
        Serial.println("[ck] phone disconnected");
        linkUp = false;
        device.onDisconnect();
        openWindow(now, CK_ADV_AFTER_DISCONNECT_MS, "after disconnect");
        break;
      case EV_LINE:
        if (!linkUp) break;  // not from the Bluetooth phone
        // Log only the size, never the contents.
        Serial.printf("[ck] request (%u bytes)\n", (unsigned)ev.len);
        device.handleLine(ev.data, ev.len);
        break;
    }
  }

  // Treat an unterminated write as complete after a short idle gap, but only
  // if it already looks like a whole JSON object (ends with '}'): the app
  // always ends its lines with a newline, and a slow radio link must not cut
  // one of its sealed frames (hex, no '}' inside) in two.
  bool idleData;
  portENTER_CRITICAL(&rxMux);
  idleData = rxLen > 0 && !rxOverflow && rxBuf[rxLen - 1] == '}' && (now - rxLastMs) > 300;
  portEXIT_CRITICAL(&rxMux);
  if (idleData) flushRxLine(loopScratch);
  pollUsb(now);

  pollTouch(now);
  bool resetHold = pollButton(now);
  checkFactoryReset(now);
  device.tick();
  updateVisibility(now);
  updateLed(now, resetHold);
  uint32_t held = now - button.pressedAt;
  updateScreen(now, resetHold && held < CK_FACTORY_RESET_HOLD_MS ? CK_FACTORY_RESET_HOLD_MS - held : 0);
  delay(5);
}
