// What the CheeseKeeper's own screen shows (128x64 monochrome OLED).
//
// Pure C++ like ck_core: the ESP32 sends the frame to an SSD1306 / SH1106
// (ck_oled.h) and the PC simulator writes it to image files, so every screen
// can be checked without hardware.
//
// Everything on the screen comes from the device's own state and its own
// decoding of the transaction, never from text supplied by the phone. That
// is what makes it worth checking: a hacked phone can lie on its own display,
// not on this one.
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "ck_core.h"

namespace ck {

constexpr int SCREEN_W = 128;
constexpr int SCREEN_H = 64;
constexpr int SCREEN_PAGES = 8;   // the controller's 8-pixel-high memory rows
constexpr int SCREEN_COLS = 21;   // 6-pixel character cells per line
constexpr int CANVAS_LINES = 16;

// How the colour screen paints a row of the frame (the OLED ignores it):
// ordinary text, the lit title bar, big text, or the button hint below the
// dotted line. Set by the drawing helpers, so every screen gets it for free.
enum class RowStyle : uint8_t { Body, Bar, Accent, Foot };

// A frame in the controller's own memory layout: bit n of px[page][x] is the
// pixel at (x, 8 * page + n). Also keeps the text it shows, line by line,
// for logs and tests.
struct Canvas {
  uint8_t px[SCREEN_PAGES][SCREEN_W];
  uint8_t style[SCREEN_H];  // RowStyle of each row
  char text[CANVAS_LINES][64];
  int lines;

  void setStyle(int y0, int y1, RowStyle s);  // rows [y0, y1)
  RowStyle rowStyle(int y) const { return static_cast<RowStyle>(style[y]); }

  void clear();
  void setPixel(int x, int y, bool on);
  bool pixel(int x, int y) const { return (px[y >> 3][x] >> (y & 7)) & 1; }
  void fillRect(int x, int y, int w, int h, bool on = true);
  // 5x7 text with its top-left corner at (x, y), 6 pixels per character.
  // invert: dark text, for use on a lit bar.
  void print(int x, int y, const char* s, bool invert = false);
  // Double-size text (12 x 14 pixels per character).
  void printBig(int x, int y, const char* s);
  bool operator==(const Canvas& o) const;
  bool operator!=(const Canvas& o) const { return !(*this == o); }

 private:
  void note(int y, const char* s);
  int lastY_;
};

// Things only the platform knows.
struct UiExtras {
  const char* fingerprint = nullptr;  // "1A2B-3C4D-5E6F-7A8B" (as in the app)
  const char* name = nullptr;         // Bluetooth name, e.g. "CheeseKeeper-1A2B"
  uint32_t resetHoldMsLeft = 0;       // > 0 while BOOT is held towards a reset
  // Bluetooth visibility while no phone is connected: -1 not reported (always
  // visible), 0 hidden until BOOT is pressed, > 0 visible for that long.
  int32_t visibleMsLeft = -1;
  bool touch = false;  // a calibrated touch screen: "tap" works like BOOT
};

// How long the outcome of a request ("SIGNED", "REFUSED", ...) stays up.
constexpr uint32_t NOTICE_MS = 5000;
// A sign request cycles through its screens (amount and recipient, payee
// warnings, fee and nonce) at this pace.
constexpr uint32_t PAGE_MS = 4000;

// Draws the screen for this state.
void renderScreen(const Status& st, const UiExtras& ex, Canvas& c);

// True when the screen shows nothing time-critical (the platform may switch
// the panel off after a while to avoid burn-in).
bool screenIsIdle(const Status& st, const UiExtras& ex);

// Decimal string `s` shortened to at most maxLen characters by dropping
// fraction digits, rounding UP if anything non-zero was dropped (a fee shown
// as a limit must never be understated). s needs room for one extra digit.
// Returns false if it cannot fit.
bool roundUpDecimal(char* s, size_t maxLen);

}  // namespace ck
