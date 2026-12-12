// Minimal driver for 240x320 SPI TFT modules with an ILI9341 controller
// (the common red 2.4" / 2.8" boards with a touch chip and an SD slot),
// used in landscape. ESP32 / Arduino only; ck_tftui.cpp decides what is drawn.
//
// Only the display pins are used here (the touch chip has its own pins and
// driver, ck_touch.h); SD (SD_*) and SDO/MISO stay unconnected. Without MISO
// the panel cannot be detected, so the screen is enabled in ck_config.h
// (CK_TFT) rather than found at start-up.
#pragma once

#include <Arduino.h>
#include <SPI.h>
#include <string.h>

#include "ck_font.h"
#include "ck_tftui.h"
#include "ck_ui.h"

namespace ck {

class Tft {
 public:
  struct Pins {
    int sck, mosi, cs, dc, rst, led;
  };

  bool begin(const Pins& p, uint8_t rotation, bool invert, uint32_t hz) {
    // The Keeper's picture and a side's: on the heap, so a build without a
    // screen (or with the OLED) does not pay for them.
    if (sprite_ == nullptr) sprite_ = static_cast<uint16_t*>(malloc(sizeof(uint16_t) * KEEPER_W * KEEPER_SPRITE_ROWS));
    if (side_ == nullptr) side_ = static_cast<uint16_t*>(malloc(sizeof(uint16_t) * SIDE_W * SIDE_H));
    if (sprite_ == nullptr || side_ == nullptr) return false;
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
  // colours changed).
  void drawFrame(const Canvas& c, Mood m) {
    if (!present_) return;
    const InkSet ink = inkSetFor(m);
    const bool all = !valid_ || memcmp(&ink, &shownInk_, sizeof(ink)) != 0;
    uint16_t row[SCREEN_W * FRAME_SCALE];
    for (int page = 0; page < SCREEN_PAGES; page++) {
      if (!all && memcmp(shown_[page], c.px[page], SCREEN_W) == 0 &&
          memcmp(shownStyle_ + page * 8, c.style + page * 8, 8) == 0)
        continue;
      const int y0 = FRAME_Y + page * 8 * FRAME_SCALE;
      begin();
      window(FRAME_X, y0, FRAME_X + SCREEN_W * FRAME_SCALE - 1, y0 + 8 * FRAME_SCALE - 1);
      for (int y = page * 8; y < page * 8 + 8; y++) {
        frameRow(c, y, ink, row);
        for (int k = 0; k < FRAME_SCALE; k++) pixels(row, SCREEN_W * FRAME_SCALE);
      }
      end();
      memcpy(shown_[page], c.px[page], SCREEN_W);
      memcpy(shownStyle_ + page * 8, c.style + page * 8, 8);
    }
    shownInk_ = ink;
    valid_ = true;
  }

  // The side areas and the time bar: each redrawn only when what it shows
  // changed (or, for confetti and other animations, every frame).
  void drawChrome(const Chrome& ch) {
    if (!present_) return;
    for (int r = 0; r < 2; r++) {
      const bool right = r == 1;
      const Side side = right ? ch.right : ch.left;
      const SideKey key{side,
                        ch.holdPct,
                        static_cast<int8_t>(ch.pressed == r ? 1 : 0),
                        ch.bubble,
                        sideAnimates(ch, right) ? ch.frame : static_cast<uint16_t>(0),
                        ch.fx};
      if (chromeValid_ && memcmp(&key, &shownSide_[r], sizeof(key)) == 0) continue;
      renderSide(ch, right, side_);
      begin();
      const int x0 = right ? SIDE_RIGHT_X : 0;
      window(x0, 0, x0 + SIDE_W - 1, SIDE_H - 1);
      pixels(side_, SIDE_W * SIDE_H);
      end();
      shownSide_[r] = key;
    }
    const uint8_t bar = ch.timePct;
    const uint16_t ink = inkFor(ch.mood);
    if (!chromeValid_ || bar != shownBar_ || ink != shownBarInk_) {
      uint16_t row[TIMEBAR_W];
      renderTimeBar(ch, row);
      begin();
      window(TIMEBAR_X, TIMEBAR_Y, TIMEBAR_X + TIMEBAR_W - 1, TIMEBAR_Y + TIMEBAR_H - 1);
      for (int k = 0; k < TIMEBAR_H; k++) pixels(row, TIMEBAR_W);
      end();
      shownBar_ = bar;
      shownBarInk_ = ink;
    }
    chromeValid_ = true;
  }

  // Everything again (after the calibration screen drew over it all).
  void redrawAll() {
    if (!present_) return;
    background();
    valid_ = false;
    keeperValid_ = false;
    chromeValid_ = false;
  }

  // Plain drawing for the touch calibration screen.
  void fill(uint16_t colour) {
    if (!present_) return;
    uint16_t row[TFT_W];
    for (int x = 0; x < TFT_W; x++) row[x] = colour;
    begin();
    window(0, 0, TFT_W - 1, TFT_H - 1);
    for (int y = 0; y < TFT_H; y++) pixels(row, TFT_W);
    end();
  }

  void rect(int x, int y, int w, int h, uint16_t colour) {
    if (!present_ || w <= 0 || h <= 0) return;
    uint16_t row[TFT_W];
    for (int i = 0; i < w && i < TFT_W; i++) row[i] = colour;
    begin();
    window(x, y, x + w - 1, y + h - 1);
    for (int k = 0; k < h; k++) pixels(row, w);
    end();
  }

  // Text in the 5x7 font, `scale` times the size, centred on cx.
  void text(int cx, int y, const char* s, uint16_t fg, uint16_t bg, int scale) {
    if (!present_) return;
    const int n = static_cast<int>(strlen(s));
    const int w = (n * 6 - 1) * scale, h = 8 * scale;
    const int x0 = cx - w / 2;
    if (n == 0 || w > TFT_W || x0 < 0) return;
    uint16_t line[TFT_W];
    begin();
    window(x0, y, x0 + w - 1, y + h - 1);
    for (int yy = 0; yy < h; yy++) {
      const int row = yy / scale;
      for (int xx = 0; xx < w; xx++) {
        const int col = xx / scale, ch = col / 6, cc = col % 6;
        bool on = false;
        if (cc < 5) {
          unsigned code = static_cast<uint8_t>(s[ch]);
          if (code < 0x20 || code > 0x80) code = '?';
          on = (FONT5X7[code - 0x20][cc] >> row) & 1;
        }
        line[xx] = on ? fg : bg;
      }
      pixels(line, w);
    }
    end();
  }

  // A target to tap: a cross with a ring.
  void target(int x, int y, uint16_t colour) {
    rect(x - 12, y - 1, 25, 3, colour);
    rect(x - 1, y - 12, 3, 25, colour);
    rect(x - 4, y - 4, 9, 9, colour);
    rect(x - 2, y - 2, 5, 5, TFT_CELLAR);
  }

  // Redraws the Keeper when its face changed: only the eyes when only they
  // moved or blinked, all of it for a new mood. `lift` moves it up (a hop)
  // or down behind the panel (rising at power-up); the picture is kept, so
  // moving it only costs the transfer.
  void drawKeeper(Mood m, float lookX, float lookY, float blink, int lift = 0) {
    if (!present_) return;
    if (lift > KEEPER_LIFT_MAX) lift = KEEPER_LIFT_MAX;
    if (lift < -KEEPER_ROWS) lift = -KEEPER_ROWS;
    const bool face = !keeperValid_ || m != kMood_ || lookX != kX_ || lookY != kY_ || blink != kBlink_;
    if (!face && lift == kLift_) return;
    if (face) {
      int x0 = 0, y0 = 0, x1 = KEEPER_W, y1 = KEEPER_SPRITE_ROWS;
      if (keeperValid_ && m == kMood_) keeperEyeBox(x0, y0, x1, y1);
      if (y1 > KEEPER_SPRITE_ROWS) y1 = KEEPER_SPRITE_ROWS;
      renderKeeper(sprite_, KEEPER_SPRITE_ROWS, m, lookX, lookY, blink, x0, y0, x1, y1);
      if (keeperValid_ && m == kMood_ && lift == 0 && kLift_ == 0) {
        // Only the eyes changed and it is not moving: send just them.
        if (y1 > KEEPER_ROWS) y1 = KEEPER_ROWS;
        begin();
        window(KEEPER_X + x0, KEEPER_Y + y0, KEEPER_X + x1 - 1, KEEPER_Y + y1 - 1);
        for (int y = y0; y < y1; y++) pixels(sprite_ + y * KEEPER_W + x0, x1 - x0);
        end();
        kMood_ = m, kX_ = lookX, kY_ = lookY, kBlink_ = blink;
        return;
      }
    }
    // The whole column above the panel: the Keeper at its height, cellar
    // above it (and nothing below the panel's top edge).
    const int top = KEEPER_Y - lift;
    uint16_t row[KEEPER_W];
    begin();
    window(KEEPER_X, 0, KEEPER_X + KEEPER_W - 1, PANEL_Y - 1);
    for (int y = 0; y < PANEL_Y; y++) {
      const int r = y - top;
      if (r >= 0 && r < KEEPER_SPRITE_ROWS) {
        pixels(sprite_ + r * KEEPER_W, KEEPER_W);
      } else {
        for (int x = 0; x < KEEPER_W; x++) row[x] = TFT_CELLAR;
        pixels(row, KEEPER_W);
      }
    }
    end();
    kMood_ = m, kX_ = lookX, kY_ = lookY, kBlink_ = blink, kLift_ = lift;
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

  struct SideKey {
    Side side;
    uint8_t hold;
    int8_t pressed;
    uint8_t bubble;
    uint16_t frame;
    uint16_t fx;
  };

  Pins pins_{};
  uint32_t hz_ = 20000000;
  bool present_ = false;
  bool valid_ = false;
  InkSet shownInk_{};
  uint8_t shown_[SCREEN_PAGES][SCREEN_W];
  uint8_t shownStyle_[SCREEN_H];
  bool keeperValid_ = false;
  Mood kMood_ = Mood::Idle;
  float kX_ = 0, kY_ = 0, kBlink_ = 0;
  int kLift_ = 0;
  uint16_t* sprite_ = nullptr;  // KEEPER_W x KEEPER_SPRITE_ROWS
  bool chromeValid_ = false;
  SideKey shownSide_[2]{};
  uint8_t shownBar_ = 0;
  uint16_t shownBarInk_ = 0;
  uint16_t* side_ = nullptr;  // SIDE_W x SIDE_H
};

}  // namespace ck
