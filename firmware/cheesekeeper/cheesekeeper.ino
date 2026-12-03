// CheeseKeeper ESP32 firmware.
//
// The ESP32 is the second factor of the CheeseKeeper wallet. It holds a
// random 32-byte device secret that the phone needs, together with the
// user's password, to decrypt the wallet key. The secret is only released
// after (1) a password-derived challenge/response proof and (2) a press of
// the BOOT button on the device.
//
// Board:   any ESP32 with Bluetooth LE (ESP32-WROOM-32 DevKit recommended)
// Core:    Arduino-ESP32 3.x  (Boards Manager: "esp32" by Espressif)
// Library: ArduinoJson 7.x
// See firmware/README.md for wiring, flashing and the LED codes.

#include <Arduino.h>
#include <BLE2902.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <Preferences.h>
#include <esp_mac.h>
#include <esp_random.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <mbedtls/md.h>

#include "ck_config.h"
#include "ck_core.h"

// ------------------------------------------------------------- platform --

static Preferences prefs;
static BLEServer* bleServer = nullptr;
static BLECharacteristic* rspChar = nullptr;
static volatile uint16_t peerMtu = 23;

class Esp32Platform : public ck::Platform {
 public:
  void randomBytes(uint8_t* out, size_t len) override { esp_fill_random(out, len); }

  bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* msg, size_t msgLen,
                  uint8_t out[32]) override {
    const mbedtls_md_info_t* info = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
    return info != nullptr && mbedtls_md_hmac(info, key, keyLen, msg, msgLen, out) == 0;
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

  void sendLine(const char* line) override {
    if (rspChar == nullptr || bleServer == nullptr || bleServer->getConnectedCount() == 0) {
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
      rspChar->setValue(const_cast<uint8_t*>(data + off), n);
      rspChar->notify();
      if (off + n < msg.length()) delay(8);
    }
    // Never log replies: they may carry the masked device secret.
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

// ----------------------------------------------- BLE -> main loop events --
//
// BLE callbacks run on the Bluetooth task. They only copy data into a queue;
// all protocol work happens on the Arduino loop task, so the core is never
// entered concurrently.

enum EventType : uint8_t { EV_LINE, EV_CONNECT, EV_DISCONNECT };

struct Event {
  uint8_t type;
  uint16_t len;
  char data[ck::MAX_LINE + 1];
};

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

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* server, esp_ble_gatts_cb_param_t* param) override {
    peerMtu = 23;
    postEvent(bleScratch, EV_CONNECT);
  }
  void onDisconnect(BLEServer* server) override { postEvent(bleScratch, EV_DISCONNECT); }
  void onMtuChanged(BLEServer* server, esp_ble_gatts_cb_param_t* param) override {
    peerMtu = param->mtu.mtu;
  }
};

class CommandCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* ch) override {
    String value = ch->getValue();
    for (size_t i = 0; i < value.length(); i++) {
      char c = value[i];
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
};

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
    if (device.ledMode() == ck::LedMode::AwaitingButton) {
      Serial.println("[ck] button: confirmed");
      device.onButtonPress();
      button.consumed = true;
    }
  }
  return false;
}

static void checkFactoryReset(uint32_t now) {
  if (!button.stablePressed || button.consumed) return;
  if (now - button.pressedAt < CK_FACTORY_RESET_HOLD_MS) return;
  button.consumed = true;
  Serial.println("[ck] button held: FACTORY RESET");
  device.factoryReset();
  flashLed(10, 60);
  if (bleServer != nullptr && bleServer->getConnectedCount() > 0) {
    bleServer->disconnect(bleServer->getConnId());
  }
}

// ----------------------------------------------------------------- setup --

static void startBle(const char* name) {
  BLEDevice::init(name);
  BLEDevice::setMTU(247);
  bleServer = BLEDevice::createServer();
  bleServer->setCallbacks(new ServerCallbacks());

  BLEService* service = bleServer->createService(CK_SERVICE_UUID);
  rspChar = service->createCharacteristic(CK_RSP_CHAR_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  rspChar->addDescriptor(new BLE2902());
  BLECharacteristic* cmdChar = service->createCharacteristic(
      CK_CMD_CHAR_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
  cmdChar->setCallbacks(new CommandCallbacks());
  service->start();

  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(CK_SERVICE_UUID);
  adv->setScanResponse(true);
  adv->setMinPreferred(0x06);
  adv->setMaxPreferred(0x12);
}

void setup() {
  Serial.begin(115200);
  delay(200);
  Serial.println();
  Serial.println("=== CheeseKeeper firmware " CK_FW_VERSION " ===");

  pinMode(CK_LED_PIN, OUTPUT);
  ledWrite(false);
  pinMode(CK_BUTTON_PIN, INPUT_PULLUP);

  events = xQueueCreate(6, sizeof(Event));
  prefs.begin("cheesekeeper", false);

  uint8_t mac[6] = {0};
  esp_read_mac(mac, ESP_MAC_BT);
  char name[32];
  snprintf(name, sizeof(name), "%s%02X%02X", CK_NAME_PREFIX, mac[4], mac[5]);

  // Bring the radio up first: the hardware RNG is only a true RNG while
  // Bluetooth or Wi-Fi is running.
  startBle(name);

  if (!device.begin()) {
    Serial.println("[ck] SELF-TEST FAILED - refusing to operate");
    return;  // never advertise; LED shows the fault pattern
  }
  Serial.printf("[ck] self-test ok; provisioned=%s failures=%u\n",
                device.provisioned() ? "yes" : "no", (unsigned)device.failures());

  BLEDevice::startAdvertising();
  Serial.printf("[ck] advertising as %s\n", name);
  flashLed(3, 120);
}

// ------------------------------------------------------------------ loop --

void loop() {
  uint32_t now = millis();

  static Event ev;
  while (events != nullptr && xQueueReceive(events, &ev, 0) == pdTRUE) {
    switch (ev.type) {
      case EV_CONNECT:
        Serial.println("[ck] phone connected");
        device.onConnect();
        break;
      case EV_DISCONNECT:
        Serial.println("[ck] phone disconnected");
        device.onDisconnect();
        if (!device.faulted()) BLEDevice::startAdvertising();
        break;
      case EV_LINE:
        // Log only the command name, never proofs or keys.
        Serial.printf("[ck] request (%u bytes)\n", (unsigned)ev.len);
        device.handleLine(ev.data, ev.len);
        break;
    }
  }

  // Treat an unterminated write as complete after a short idle gap.
  bool idleData;
  portENTER_CRITICAL(&rxMux);
  idleData = rxLen > 0 && (now - rxLastMs) > 300;
  portEXIT_CRITICAL(&rxMux);
  if (idleData) flushRxLine(loopScratch);

  bool resetHold = pollButton(now);
  checkFactoryReset(now);
  device.tick();
  updateLed(now, resetHold);
  delay(5);
}
