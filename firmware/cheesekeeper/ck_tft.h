// Minimal driver for 240x320 SPI TFT modules with an ILI9341 controller
// (the common red 2.4" / 2.8" boards with a touch chip and an SD slot),
// used in landscape. ESP32 / Arduino only; ck_tftui.cpp decides what is drawn.
//
// Only the display pins are used: touch (T_*), SD (SD_*) and SDO/MISO stay
// unconnected. Without MISO the panel cannot be detected, so the screen is
// enabled in ck_config.h (CK_TFT) rather than found at start-up.
#pragma once

#include <Arduino.h>
#include <SPI.h>
#include <string.h>

#include "ck_tftui.h"
#include "ck_ui.h"

namespace ck {

class Tft {
 public:
  struct Pins {
    int sck, mosi, cs, dc, rst, led;
  };

  bool begin(const Pins& p, uint8_t rotation, bool invert, uint32_t hz) {
    pins_ = p;
    hz_ = hz;
    pinMode(p.cs, OUTPUT);
    digitalWrite(p.cs, HIGH);
    pinMode(p.dc, OUTPUT);
    digitalWrite(p.dc, HIGH);
    if (p.led >= 0) {
      pinMode(p.led, OUTPUT);
      digitalWrite(p.led, LOW);  // backlight off until the first picture
    }
    SPI.begin(p.sck, -1, p.mosi, -1);
    if (p.rst >= 0) {
      pinMode(p.rst, OUTPUT);
      digitalWrite(p.rst, HIGH);
      delay(5);
      digitalWrite(p.rst, LOW);
      delay(20);
      digitalWrite(p.rst, HIGH);
      delay(150);
    } else {
      command(0x01);  // software reset
      delay(150);
    }
    // Power, timing and gamma settings for ILI9341 panels.
    static const uint8_t init[] = {
        0xEF, 3, 0x03, 0x80, 0x02,
        0xCF, 3, 0x00, 0xC1, 0x30,
        0xED, 4, 0x64, 0x03, 0x12, 0x81,
        0xE8, 3, 0x85, 0x00, 0x78,
        0xCB, 5, 0x39, 0x2C, 0x00, 0x34, 0x02,
        0xF7, 1, 0x20,
        0xEA, 2, 0x00, 0x00,
        0xC0, 1, 0x23,                    // power control 1
        0xC1, 1, 0x10,                    // power control 2
        0xC5, 2, 0x3E, 0x28,              // VCOM 1
        0xC7, 1, 0x86,                    // VCOM 2
        0x37, 1, 0x00,                    // no vertical scroll
        0x3A, 1, 0x55,                    // 16-bit colour
        0xB1, 2, 0x00, 0x18,              // frame rate 79 Hz
        0xB6, 3, 0x08, 0x82, 0x27,        // display function
        0xF2, 1, 0x00,                    // 3-gamma off
        0x26, 1, 0x01,                    // gamma curve 1
        0xE0, 15, 0x0F, 0x31, 0x2B, 0x0C, 0x0E, 0x08, 0x4E, 0xF1, 0x37, 0x07, 0x10, 0x03, 0x0E, 0x09, 0x00,
        0xE1, 15, 0x00, 0x0E, 0x14, 0x03, 0x11, 0x07, 0x31, 0xC1, 0x48, 0x08, 0x0F, 0x0C, 0x31, 0x36, 0x0F,
    };
    for (size_t i = 0; i < sizeof(init);) {
      uint8_t cmd = init[i], n = init[i + 1];
      command(cmd, init + i + 2, n);
      i += 2 + n;
    }
    // Landscape. Rotation 1 and 3 differ by 180 degrees (pin header left or
    // right); BGR colour order, as on these modules.
    const uint8_t madctl = rotation == 3 ? 0xE8 : 0x28;
    command(0x36, &madctl, 1);
    command(invert ? 0x21 : 0x20);
    command(0x11);  // sleep out
    delay(120);
    command(0x29);  // display on
    present_ = true;
    background();
    if (p.led >= 0) digitalWrite(p.led, HIGH);
    return true;
  }

  bool present() const { return present_; }

  void power(bool on) {
    if (!present_) return;
    if (pins_.led >= 0) digitalWrite(pins_.led, on ? HIGH : LOW);
    command(on ? 0x29 : 0x28);
  }

  // Sends the rows of the 128x64 screen that changed (all of them when the
  // colour changed).
  void drawFrame(const Canvas& c, Mood m) {
    if (!present_) return;
    const uint16_t ink = inkFor(m);
    const bool all = !valid_ || ink != shownInk_;
    uint16_t row[SCREEN_W * FRAME_SCALE];
    for (int page = 0; page < SCREEN_PAGES; page++) {
      if (!all && memcmp(shown_[page], c.px[page], SCREEN_W) == 0) continue;
      const int y0 = FRAME_Y + page * 8 * FRAME_SCALE;
      begin();
      window(FRAME_X, y0, FRAME_X + SCREEN_W * FRAME_SCALE - 1, y0 + 8 * FRAME_SCALE - 1);
      for (int y = page * 8; y < page * 8 + 8; y++) {
        frameRow(c, y, ink, TFT_RIND, row);
        for (int k = 0; k < FRAME_SCALE; k++) pixels(row, SCREEN_W * FRAME_SCALE);
      }
      end();
      memcpy(shown_[page], c.px[page], SCREEN_W);
    }
    shownInk_ = ink;
    valid_ = true;
  }

  // Redraws the Keeper when its face changed: only the eyes when only they
  // moved or blinked, all of it for a new mood.
  void drawKeeper(Mood m, float lookX, float lookY, float blink) {
    if (!present_) return;
    if (keeperValid_ && m == kMood_ && lookX == kX_ && lookY == kY_ && blink == kBlink_) return;
    int x0 = 0, y0 = 0, x1 = KEEPER_W, y1 = KEEPER_ROWS;
    if (keeperValid_ && m == kMood_) keeperEyeBox(x0, y0, x1, y1);
    if (y1 > KEEPER_ROWS) y1 = KEEPER_ROWS;
    renderKeeper(sprite_, KEEPER_ROWS, m, lookX, lookY, blink, x0, y0, x1, y1);
    begin();
    window(KEEPER_X + x0, KEEPER_Y + y0, KEEPER_X + x1 - 1, KEEPER_Y + y1 - 1);
    for (int y = y0; y < y1; y++) pixels(sprite_ + y * KEEPER_W + x0, x1 - x0);
    end();
    kMood_ = m, kX_ = lookX, kY_ = lookY, kBlink_ = blink;
    keeperValid_ = true;
  }

 private:
  void begin() { SPI.beginTransaction(SPISettings(hz_, MSBFIRST, SPI_MODE0)); }
  void end() {
    digitalWrite(pins_.cs, HIGH);
    SPI.endTransaction();
  }

  void command(uint8_t cmd, const uint8_t* data = nullptr, size_t n = 0) {
    begin();
    writeCommand(cmd);
    if (n) SPI.writeBytes(data, n);
    end();
  }

  void writeCommand(uint8_t cmd) {
    digitalWrite(pins_.cs, LOW);
    digitalWrite(pins_.dc, LOW);
    SPI.write(cmd);
    digitalWrite(pins_.dc, HIGH);
  }

  void window(int x0, int y0, int x1, int y1) {
    const uint8_t cols[] = {static_cast<uint8_t>(x0 >> 8), static_cast<uint8_t>(x0), static_cast<uint8_t>(x1 >> 8),
                            static_cast<uint8_t>(x1)};
    const uint8_t rows[] = {static_cast<uint8_t>(y0 >> 8), static_cast<uint8_t>(y0), static_cast<uint8_t>(y1 >> 8),
                            static_cast<uint8_t>(y1)};
    writeCommand(0x2A);
    SPI.writeBytes(cols, 4);
    writeCommand(0x2B);
    SPI.writeBytes(rows, 4);
    writeCommand(0x2C);  // memory write follows
  }

  // RGB565, high byte first.
  void pixels(const uint16_t* px, size_t n) {
    uint8_t buf[128];
    size_t k = 0;
    for (size_t i = 0; i < n; i++) {
      buf[k++] = static_cast<uint8_t>(px[i] >> 8);
      buf[k++] = static_cast<uint8_t>(px[i]);
      if (k == sizeof(buf)) {
        SPI.writeBytes(buf, k);
        k = 0;
      }
    }
    if (k) SPI.writeBytes(buf, k);
  }

  // Cellar background and the rounded panel, row by row.
  void background() {
    uint16_t row[TFT_W];
    begin();
    window(0, 0, TFT_W - 1, TFT_H - 1);
    for (int y = 0; y < TFT_H; y++) {
      for (int x = 0; x < TFT_W; x++) {
        bool edge = false;
        row[x] = panelPixel(x, y, &edge) ? (edge ? TFT_RIND_EDGE : TFT_RIND) : TFT_CELLAR;
      }
      pixels(row, TFT_W);
    }
    end();
  }

  Pins pins_{};
  uint32_t hz_ = 20000000;
  bool present_ = false;
  bool valid_ = false;
  uint16_t shownInk_ = 0;
  uint8_t shown_[SCREEN_PAGES][SCREEN_W];
  bool keeperValid_ = false;
  Mood kMood_ = Mood::Idle;
  float kX_ = 0, kY_ = 0, kBlink_ = 0;
  uint16_t sprite_[KEEPER_W * KEEPER_ROWS];
};

}  // namespace ck
