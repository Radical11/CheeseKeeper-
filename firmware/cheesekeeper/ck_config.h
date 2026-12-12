// Board / behaviour configuration for the CheeseKeeper ESP32 firmware.
// Adjust the pins here if your board differs from a standard ESP32 DevKit.
#pragma once

// Status LED. Boards whose Arduino variant defines LED_BUILTIN (e.g. the
// RGB LED on ESP32-S3/C3 DevKits) use it. Classic "ESP32 DevKit V1" boards
// have a blue LED on GPIO 2; ESP32-DevKitC has none: wire an LED + 330 ohm
// resistor from GPIO 2 to GND.
#if defined(LED_BUILTIN)
#define CK_LED_PIN LED_BUILTIN
#else
#define CK_LED_PIN 2
#endif
#define CK_LED_ACTIVE_HIGH 1

// Confirmation button: the "BOOT" button found on every DevKit, so no extra
// hardware is needed. Active LOW with the internal pull-up. It is GPIO 0 on
// ESP32/ESP32-S3 and GPIO 9 on the RISC-V chips (C2/C3/C5/C6/H2).
#if defined(CONFIG_IDF_TARGET_ESP32C2) || defined(CONFIG_IDF_TARGET_ESP32C3) || \
    defined(CONFIG_IDF_TARGET_ESP32C5) || defined(CONFIG_IDF_TARGET_ESP32C6) || defined(CONFIG_IDF_TARGET_ESP32H2)
#define CK_BUTTON_PIN 9
#else
#define CK_BUTTON_PIN 0
#endif

// Optional screen: a 128x64 OLED module on I2C (SSD1306 0.96" or SH1106 1.3",
// address 0x3C or 0x3D, 4 pins: VCC to 3V3, GND, SDA, SCL). The firmware
// looks for it at start-up and works without it. With a screen the device
// shows every transaction (amount, full recipient address, fee) itself, so
// you never have to trust the phone's display.
#define CK_DISPLAY 1  // 0: never look for a screen
// Default pins. ESP32: 21/22. ESP32-S3: 8/9. RISC-V chips: 5/6 (their usual
// I2C pins 8/9 are the LED and the BOOT button).
#if defined(CONFIG_IDF_TARGET_ESP32C2) || defined(CONFIG_IDF_TARGET_ESP32C3) || \
    defined(CONFIG_IDF_TARGET_ESP32C5) || defined(CONFIG_IDF_TARGET_ESP32C6) || defined(CONFIG_IDF_TARGET_ESP32H2)
#define CK_OLED_SDA 5
#define CK_OLED_SCL 6
#elif defined(CONFIG_IDF_TARGET_ESP32S3) || defined(CONFIG_IDF_TARGET_ESP32S2)
#define CK_OLED_SDA 8
#define CK_OLED_SCL 9
#else
#define CK_OLED_SDA 21
#define CK_OLED_SCL 22
#endif
// 1.3" modules usually carry an SH1106: if the picture is shifted with a
// stripe of noise on the right, set this to 1.
#define CK_OLED_SH1106 0
// 1: turn the picture upside down (module mounted the other way round).
#define CK_OLED_ROTATE 0
// Switch the panel off after this long with nothing to show (OLEDs burn in).
// Any event or a short BOOT press wakes it.
#define CK_SCREEN_SAVER_MS 60000

// Optional colour screen: a 2.4" / 2.8" 240x320 SPI TFT with an ILI9341
// controller (the red module with touch and SD pads), used in landscape. It
// shows the same screens as the OLED, twice the size, with the Keeper mascot.
// Wiring on an ESP32 DevKit (V1/V2, 30 or 38 pins):
//   VCC -> VIN (5 V)    GND -> GND        CS  -> D5 (GPIO 5)
//   RESET -> TX2 (17)   DC  -> RX2 (16)   SDI(MOSI) -> D23   SCK -> D18
//   LED -> D4 (backlight)   SDO(MISO), SD_* -> not connected
//   Touch (optional, below): T_CLK D32, T_CS D33, T_DIN D25, T_DO D26, T_IRQ D27
// Without MISO the module cannot be detected: set CK_TFT to 0 if you have
// none, or the device will report a screen it does not have. An OLED found on
// I2C is used instead of the TFT.
#ifndef CK_TFT  // or pass -DCK_TFT=0 / 1 to the compiler
#if defined(CONFIG_IDF_TARGET_ESP32)
#define CK_TFT 1
#else
#define CK_TFT 0  // pins below are for the classic ESP32; adjust them first
#endif
#endif
#define CK_TFT_SCK 18
#define CK_TFT_MOSI 23
#define CK_TFT_CS 5
#define CK_TFT_DC 16
#define CK_TFT_RST 17
#define CK_TFT_LED 4  // -1 if the LED pin is tied to 3V3
// 1: landscape; 3: the same turned upside down.
#define CK_TFT_ROTATION 1
// 1 if colours come out inverted (white background, dark cheese).
#define CK_TFT_INVERT 0
// SPI clock. 20 MHz is safe on breadboard wires; short wires take 40 MHz.
#define CK_TFT_SPI_HZ 20000000
// A TFT does not burn in: it switches its backlight off later.
#define CK_TFT_SCREEN_SAVER_MS 300000

// The TFT module's resistive touch panel (XPT2046), on five pins of its own:
// five wires in the module's order to five pins in a row on the DevKit's
// left-hand header (D32, D33, D25, D26, D27). Found at start-up (nothing
// changes without it) and calibrated on the first start: tap the crosses.
// Touch the screen while the device starts to calibrate again.
#ifndef CK_TOUCH
#define CK_TOUCH CK_TFT
#endif
#define CK_TOUCH_CLK 32   // T_CLK
#define CK_TOUCH_CS 33    // T_CS
#define CK_TOUCH_DIN 25   // T_DIN
#define CK_TOUCH_DOUT 26  // T_DO
#define CK_TOUCH_IRQ 27   // T_IRQ (-1 if not wired)
// A tap on OK or NO counts only once the request has been on the screen this
// long: a finger already on the glass cannot answer what it has not seen.
#define CK_TOUCH_ARM_MS 1000

// Require a physical button press before the device releases its secret,
// accepts a new owner, or wipes itself. Leave this on: it is what makes a
// remote attacker unable to use the device even if they know the password.
#define CK_REQUIRE_BUTTON 1

// Holding the button this long (after boot) erases the device.
#define CK_FACTORY_RESET_HOLD_MS 10000

// Wrong passwords allowed before the device erases its secret.
#define CK_MAX_FAILURES 10

// Radio exposure. A set-up device advertises only on demand: for
// CK_ADV_WINDOW_MS after power-up or a short BOOT press, and for
// CK_ADV_AFTER_DISCONNECT_MS after the phone disconnects (so it can come
// back). The rest of the time nobody nearby can see it, track it or poke at
// its Bluetooth stack. A device that is not set up yet stays visible.
#define CK_ADV_ON_DEMAND 1
#define CK_ADV_WINDOW_MS 60000
#define CK_ADV_AFTER_DISCONNECT_MS 30000

// USB link (Web Serial): ends after this long without a line from the app
// (it sends a keepalive every 20 s), and the serial receive buffer.
#ifndef CK_USB_IDLE_MS
#define CK_USB_IDLE_MS 60000
#endif
#ifndef CK_USB_RX_BUFFER
#define CK_USB_RX_BUFFER 4096
#endif
// A fresh random (static) Bluetooth address each time it starts advertising,
// so sightings cannot be linked. The app finds the device by its service and
// proves it is yours by its pinned identity key, not by its address.
#define CK_BLE_RANDOM_ADDRESS 1
// Transmit power in dBm (-12, -9, -6, -3, 0, 3, 6, 9): less range, fewer
// listeners. Raise it if the phone struggles to connect.
#define CK_BLE_TX_DBM (-6)

// Advertised name prefix; the last two MAC bytes are appended, e.g.
// "CheeseKeeper-1A2B". The app finds the device by service UUID.
#define CK_NAME_PREFIX "CheeseKeeper-"

// GATT layout. Must match lib/core/device/ble_transport.dart.
#define CK_SERVICE_UUID "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CK_CMD_CHAR_UUID "beb5483e-36e1-4688-b7f5-ea07361b26a8"  // write
#define CK_RSP_CHAR_UUID "beb5483f-36e1-4688-b7f5-ea07361b26a8"  // notify
