// Layout and drawing for the optional colour screen: a 320x240 (landscape)
// SPI TFT such as the common red 2.4" ILI9341 module.
//
// The colour screen shows exactly the same screens as the 128x64 OLED
// (ck_ui.cpp draws them, at twice the size here) with the Keeper, the app's
// cheese mascot, peeking over the top of the panel. Its face follows what the
// device is doing: it watches a payment, looks alarmed at a lookalike address
// or a refusal, and cheers when a signature goes out.
//
// Pure C++ like ck_ui: the ESP32 driver (ck_tft.h) pushes the pixels, the PC
// simulator writes them to image files.
#pragma once

#include <stdint.h>

#include "ck_core.h"
#include "ck_ui.h"

namespace ck {

constexpr int TFT_W = 320;
constexpr int TFT_H = 240;

// The 128x64 screen, drawn at 2x inside a rounded panel at the bottom.
constexpr int FRAME_SCALE = 2;
constexpr int FRAME_X = (TFT_W - SCREEN_W * FRAME_SCALE) / 2;  // 32
constexpr int FRAME_Y = TFT_H - SCREEN_H * FRAME_SCALE - 10;   // 102
constexpr int PANEL_X = FRAME_X - 10;
constexpr int PANEL_Y = FRAME_Y - 8;
constexpr int PANEL_W = SCREEN_W * FRAME_SCALE + 20;
constexpr int PANEL_H = SCREEN_H * FRAME_SCALE + 16;

// The Keeper sits above the panel; its lower part is hidden behind it.
constexpr int KEEPER_W = 132;
constexpr int KEEPER_H = 110;  // KEEPER_W / 1.2
constexpr int KEEPER_X = (TFT_W - KEEPER_W) / 2;
constexpr int KEEPER_Y = PANEL_Y - 87;               // eyes clear of the panel
constexpr int KEEPER_ROWS = PANEL_Y - KEEPER_Y;      // rows actually drawn

enum class Mood : uint8_t { Idle, Watching, Thinking, Shy, Alarmed, Happy, Sleepy };

constexpr uint16_t rgb565(uint8_t r, uint8_t g, uint8_t b) {
  return static_cast<uint16_t>(((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3));
}

// The app's palette (lib/theme.dart).
constexpr uint16_t TFT_CELLAR = rgb565(0x22, 0x1B, 0x13);
constexpr uint16_t TFT_RIND = rgb565(0x2F, 0x26, 0x1B);
constexpr uint16_t TFT_RIND_EDGE = rgb565(0x57, 0x48, 0x33);
constexpr uint16_t TFT_CHEDDAR = rgb565(0xFF, 0xC8, 0x3D);
constexpr uint16_t TFT_WAX = rgb565(0xF0, 0x5A, 0x50);
constexpr uint16_t TFT_CHIVE = rgb565(0x9D, 0xCB, 0x6A);

// What the Keeper's face shows for this state.
Mood moodFor(const Status& st, const UiExtras& ex);

// Colour of the lit pixels of the 128x64 screen: red for warnings and
// refusals, green after a signature, cheese yellow otherwise.
uint16_t inkFor(Mood m);

// Where the pupils point (-1..1) when the mood decides it.
void defaultLook(Mood m, float& x, float& y);

// Draws the first `rows` rows of the Keeper (KEEPER_W x KEEPER_H) into buf,
// row-major RGB565 with a stride of KEEPER_W, on the cellar background;
// only the pixels in [x0, x1) x [y0, y1). blink: 0 open .. 1 shut.
void renderKeeper(uint16_t* buf, int rows, Mood m, float lookX, float lookY, float blink, int x0 = 0, int y0 = 0,
                  int x1 = KEEPER_W, int y1 = KEEPER_H);

// The part of the Keeper that changes when only its eyes move or blink.
void keeperEyeBox(int& x0, int& y0, int& x1, int& y1);

// One row (0..63) of the 128x64 screen at FRAME_SCALE: SCREEN_W * 2 pixels.
void frameRow(const Canvas& c, int y, uint16_t on, uint16_t off, uint16_t* out);

// True if (x, y) lies on the panel's rounded rectangle; *edge says whether it
// is on its outline.
bool panelPixel(int x, int y, bool* edge);

// The whole picture (TFT_W x TFT_H RGB565), for the simulator and tests.
void composeTft(const Canvas& c, Mood m, float lookX, float lookY, float blink, uint16_t* out);

}  // namespace ck
