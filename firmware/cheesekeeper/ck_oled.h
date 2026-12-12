// Minimal driver for 128x64 monochrome OLED modules on I2C: SSD1306 (0.96")
// and SH1106 (1.3"). ESP32 / Arduino only; the frame itself is drawn by the
// portable ck_ui.cpp.
//
// The screen is optional. begin() looks for a module at 0x3C / 0x3D and
// returns false (and releases the pins) when there is none, so the same
// firmware runs on a bare DevKit.
#pragma once

#include <Arduino.h>
#include <Wire.h>
#include <string.h>

#include "ck_ui.h"

namespace ck {

class Oled {
 public:
  bool begin(int sda, int scl, bool sh1106, bool rotate) {
    sh1106_ = sh1106;
    if (!Wire.begin(sda, scl, 400000)) return false;
    Wire.setTimeOut(20);
    for (uint8_t a : {static_cast<uint8_t>(0x3C), static_cast<uint8_t>(0x3D)}) {
      Wire.beginTransmission(a);
      if (Wire.endTransmission() == 0) {
        addr_ = a;
        break;
      }
    }
    if (addr_ == 0) {
      Wire.end();
      return false;
    }
    const uint8_t init[] = {
        0xAE,                   // display off
        0xD5, 0x80,             // clock divide / oscillator
        0xA8, 0x3F,             // multiplex: 64 rows
        0xD3, 0x00,             // no display offset
        0x40,                   // start line 0
        0x8D, 0x14,             // SSD1306 charge pump on (SH1106 ignores it)
        static_cast<uint8_t>(rotate ? 0xA0 : 0xA1),  // column order
        static_cast<uint8_t>(rotate ? 0xC0 : 0xC8),  // row order
        0xDA, 0x12,             // COM pins for 64 rows
        0x81, 0xCF,             // contrast
        0xD9, 0xF1,             // pre-charge
        0xDB, 0x40,             // VCOMH level
        0xA4,                   // show RAM contents
        0xA6,                   // not inverted
    };
    bool ok = command(init, sizeof(init));
    if (sh1106_) {
      const uint8_t dcdc[] = {0xAD, 0x8B};  // SH1106 DC-DC converter on
      ok = ok && command(dcdc, sizeof(dcdc));
    } else {
      const uint8_t mode[] = {0x20, 0x02, 0x2E};  // page addressing, no scrolling
      ok = ok && command(mode, sizeof(mode));
    }
    valid_ = false;
    present_ = ok;
    if (ok) {
      Canvas blank;
      blank.clear();
      draw(blank);
      power(true);
    }
    return ok;
  }

  bool present() const { return present_; }

  void power(bool on) {
    if (!present_) return;
    const uint8_t cmd = on ? 0xAF : 0xAE;
    command(&cmd, 1);
  }

  // Sends the pages that changed since the last call.
  void draw(const Canvas& c) {
    if (!present_) return;
    const uint8_t col = sh1106_ ? 2 : 0;  // SH1106 RAM is 132 columns wide, centred
    for (uint8_t page = 0; page < SCREEN_PAGES; page++) {
      if (valid_ && memcmp(shown_[page], c.px[page], SCREEN_W) == 0) continue;
      const uint8_t addr[] = {static_cast<uint8_t>(0xB0 | page), static_cast<uint8_t>(col & 0x0F),
                              static_cast<uint8_t>(0x10 | (col >> 4))};
      if (!command(addr, sizeof(addr))) return;
      for (int off = 0; off < SCREEN_W; off += 32) {
        Wire.beginTransmission(addr_);
        Wire.write(0x40);  // data stream
        Wire.write(c.px[page] + off, 32);
        if (Wire.endTransmission() != 0) return;
      }
      memcpy(shown_[page], c.px[page], SCREEN_W);
    }
    valid_ = true;
  }

 private:
  bool command(const uint8_t* cmds, size_t n) {
    Wire.beginTransmission(addr_);
    Wire.write(0x00);  // command stream
    Wire.write(cmds, n);
    return Wire.endTransmission() == 0;
  }

  uint8_t addr_ = 0;
  bool sh1106_ = false;
  bool present_ = false;
  bool valid_ = false;
  uint8_t shown_[SCREEN_PAGES][SCREEN_W];
};

}  // namespace ck
