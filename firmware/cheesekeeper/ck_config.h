// Board / behaviour configuration for the CheeseKeeper ESP32 firmware.
// Adjust the pins here if your board differs from a standard ESP32 DevKit.
#pragma once

// Status LED. Most "ESP32 DevKit V1" boards have a blue LED on GPIO 2.
// ESP32-DevKitC has no user LED: wire LED + 330 ohm resistor from GPIO 2 to GND.
#define CK_LED_PIN 2
#define CK_LED_ACTIVE_HIGH 1

// Confirmation button. GPIO 0 is the "BOOT" button found on every DevKit,
// so no extra hardware is needed. Active LOW with the internal pull-up.
#define CK_BUTTON_PIN 0

// Require a physical button press before the device releases its secret,
// accepts a new owner, or wipes itself. Leave this on: it is what makes a
// remote attacker unable to use the device even if they know the password.
#define CK_REQUIRE_BUTTON 1

// Holding the button this long (after boot) erases the device.
#define CK_FACTORY_RESET_HOLD_MS 10000

// Wrong passwords allowed before the device erases its secret.
#define CK_MAX_FAILURES 10

// Advertised name prefix; the last two MAC bytes are appended, e.g.
// "CheeseKeeper-1A2B". The app finds the device by service UUID.
#define CK_NAME_PREFIX "CheeseKeeper-"

// GATT layout. Must match lib/core/device/ble_transport.dart.
#define CK_SERVICE_UUID "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CK_CMD_CHAR_UUID "beb5483e-36e1-4688-b7f5-ea07361b26a8"  // write
#define CK_RSP_CHAR_UUID "beb5483f-36e1-4688-b7f5-ea07361b26a8"  // notify
