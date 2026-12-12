// CheeseKeeper hardware check.
//
// Flash this first on a new board to confirm the parts CheeseKeeper relies
// on all work, before flashing the real firmware:
//   1. Serial monitor (115200 baud) prints chip info.
//   2. The status LED blinks.
//   3. Pressing the BOOT button prints "button DOWN/UP" and lights the LED.
//   4. SHA-256 (mbedTLS) and the hardware RNG pass a quick test.
//   5. Bluetooth LE advertises as "CK-Check-XXXX" with the CheeseKeeper
//      service UUID: it should appear in nRF Connect, or in the app's device
//      picker (it will not answer the protocol - that is expected).
//
// Uses the same pin/UUID configuration as the main firmware.

#include <Arduino.h>
#include <BLE.h>
#include <esp_mac.h>
#include <esp_random.h>
#include <mbedtls/md.h>

#include "../../cheesekeeper/ck_config.h"

static bool sha256Ok() {
  // SHA-256("abc") from FIPS 180-2.
  static const uint8_t expected[32] = {0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40,
                                       0xde, 0x5d, 0xae, 0x22, 0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17,
                                       0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad};
  uint8_t out[32];
  const mbedtls_md_info_t* info = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  if (info == nullptr || mbedtls_md(info, (const uint8_t*)"abc", 3, out) != 0) return false;
  return memcmp(out, expected, 32) == 0;
}

static bool rngOk() {
  uint8_t a[32], b[32];
  esp_fill_random(a, sizeof(a));
  esp_fill_random(b, sizeof(b));
  int zeros = 0;
  for (uint8_t v : a) zeros += v == 0;
  return memcmp(a, b, sizeof(a)) != 0 && zeros < 8;
}

static void led(bool on) { digitalWrite(CK_LED_PIN, (on == (CK_LED_ACTIVE_HIGH != 0)) ? HIGH : LOW); }

void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.println("\n=== CheeseKeeper hardware check ===");
  Serial.printf("chip: %s rev %d, %d core(s), %lu MHz\n", ESP.getChipModel(), ESP.getChipRevision(),
                ESP.getChipCores(), (unsigned long)ESP.getCpuFreqMHz());
  Serial.printf("flash: %lu KB, free heap: %lu B\n", (unsigned long)(ESP.getFlashChipSize() / 1024),
                (unsigned long)ESP.getFreeHeap());
  Serial.printf("LED pin: %d, button pin: %d\n", (int)CK_LED_PIN, (int)CK_BUTTON_PIN);

  pinMode(CK_LED_PIN, OUTPUT);
  pinMode(CK_BUTTON_PIN, INPUT_PULLUP);

  uint8_t mac[6] = {0};
  esp_read_mac(mac, ESP_MAC_BT);
  char name[24];
  snprintf(name, sizeof(name), "CK-Check-%02X%02X", mac[4], mac[5]);

  BTStatus st = BLE.begin(name);
  Serial.printf("BLE init: %s\n", st ? "ok" : st.toString());
  if (st) {
    BLEServer server = BLE.createServer();
    BLEService svc = server.createService(BLEUUID(CK_SERVICE_UUID));
    (void)svc;
    server.start();
    BLEAdvertising adv = BLE.getAdvertising();
    adv.addServiceUUID(BLEUUID(CK_SERVICE_UUID));
    adv.setName(name);
    adv.setScanResponse(true);
    BTStatus a = adv.start();
    Serial.printf("BLE advertising as %s: %s\n", name, a ? "ok" : a.toString());
  }

  // The RNG is a true RNG only while the radio runs, so test it after BLE.
  Serial.printf("SHA-256 self-test: %s\n", sha256Ok() ? "PASS" : "FAIL");
  Serial.printf("RNG sanity check: %s\n", rngOk() ? "PASS" : "FAIL");
  Serial.println("Press the BOOT button; the LED should light while it is held.");
}

void loop() {
  static bool last = false;
  bool down = digitalRead(CK_BUTTON_PIN) == LOW;
  if (down != last) {
    Serial.println(down ? "button DOWN" : "button UP");
    last = down;
  }
  led(down || (millis() % 1000) < 100);
  delay(10);
}
