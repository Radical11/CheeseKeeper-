// Layout and drawing for the optional colour screen: a 320x240 (landscape)
// SPI TFT such as the common red 2.4" / 2.8" ILI9341 module, with or without
// its resistive touch panel (XPT2046).
//
// The colour screen shows exactly the same screens as the 128x64 OLED
// (ck_ui.cpp draws them, at twice the size here, in colour: a lit title bar,
// big words in the accent colour, the button hint below) with the Keeper,
// the app's cheese mascot, peeking over the top of the panel. Its face
// follows what the device is doing: it watches a payment, looks alarmed at a
// lookalike address or a refusal, and cheers (with confetti) when a
// signature goes out.
//
// Left and right of the Keeper sit the answers: with a touch panel, big NO
// and OK buttons (OK fills up while it is held for a lookalike or a high
// fee); without one, how to answer with the BOOT button. A thin bar under
// the frame runs down while a request waits.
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
constexpr int KEEPER_ROWS = PANEL_Y - KEEPER_Y;      // rows shown at rest
// It hops up to this many pixels (and rises from behind the panel at
// power-up), so its picture keeps that many rows more.
constexpr int KEEPER_LIFT_MAX = KEEPER_Y;
constexpr int KEEPER_SPRITE_ROWS = KEEPER_ROWS + KEEPER_LIFT_MAX;

// The two areas left and right of the Keeper, above the panel.
constexpr int SIDE_W = KEEPER_X;                    // 94
constexpr int SIDE_H = PANEL_Y;                     // 94
constexpr int SIDE_RIGHT_X = KEEPER_X + KEEPER_W;   // 226

// The time bar inside the panel, under the frame.
constexpr int TIMEBAR_X = FRAME_X;
constexpr int TIMEBAR_Y = FRAME_Y + SCREEN_H * FRAME_SCALE + 2;
constexpr int TIMEBAR_W = SCREEN_W * FRAME_SCALE;
constexpr int TIMEBAR_H = 3;

// Laugh (tickled) and Purr (stroked) only come from touch play.
enum class Mood : uint8_t { Idle, Watching, Thinking, Shy, Alarmed, Happy, Sleepy, Laugh, Purr };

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
constexpr uint16_t TFT_BRIE = rgb565(0xFF, 0xF5, 0xDD);
constexpr uint16_t TFT_CURD = rgb565(0xFF, 0xE8, 0x9A);
constexpr uint16_t TFT_INK = rgb565(0x24, 0x19, 0x0E);

// What the Keeper's face shows for this state.
Mood moodFor(const Status& st, const UiExtras& ex);

// The colours of the frame for a mood: the title bar and its text, big
// words, ordinary text and the button hint. Red for warnings and refusals,
// green after a signature, cheese yellow otherwise.
struct InkSet {
  uint16_t bar, barText, accent, body, foot;
};
InkSet inkSetFor(Mood m);
// The accent colour alone (the time bar, the OLED-era single colour).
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

// Where the pupils point (-1..1) to look at a touch at (x, y) on the screen,
// with the Keeper lifted by `lift` pixels.
void keeperLookAt(int x, int y, int lift, float& lookX, float& lookY);

// Stroking the Keeper: a finger going back and forth across it.
class StrokeDetector {
 public:
  void start(int x);
  // True once the finger has turned back twice, each way at least
  // STROKE_MIN_PX (and from then on until the next start).
  bool move(int x);

 private:
  int lastX_ = 0, dir_ = 0, flips_ = 0, since_ = 0;
};
constexpr int STROKE_MIN_PX = 8;

// Three pokes within TICKLE_MS of each other make a tickle.
class PokeCounter {
 public:
  // True on the poke that makes it a tickle (the count starts again).
  bool poke(uint32_t now);

 private:
  uint32_t last_ = 0;
  uint8_t count_ = 0;
};
constexpr uint32_t TICKLE_MS = 1300;

// One row (0..63) of the 128x64 screen at FRAME_SCALE: SCREEN_W * 2 pixels,
// coloured by the row's style.
void frameRow(const Canvas& c, int y, const InkSet& ink, uint16_t* out);

// True if (x, y) lies on the panel's rounded rectangle; *edge (if given)
// says whether it is on its outline.
bool panelPixel(int x, int y, bool* edge);

// ------------------------------------------------------------ the sides --

// What one side area shows.
enum class Side : uint8_t {
  Empty,
  // Touch buttons.
  No,     // red: refuse now
  Ok,     // green: confirm (a rule change)
  Sign,   // green: sign the payment
  Pair,   // green: pair with this phone
  Erase,  // red: confirm erasing the device
  Hold,   // green, fills up while held: sign a lookalike / high-fee payment
  Done,   // the receive address was checked
  Next,   // next page of the recovery phrase
  Words,  // back from the quiz to the words
  // Without a touch panel: how to answer with BOOT.
  BootPress,
  BootHold,
  WaitNo,
  // Decoration.
  Zzz,     // dozing: no phone connected
  Bubble,  // the Keeper says something (it was poked)
  Hearts,  // hearts float up (it is being stroked or hugged)
  Snack,   // a cheese crumb to feed it: tap it
  Warn,    // factory-reset hold, fault
};

// Everything the sides and the time bar show, worked out from the state.
struct Chrome {
  Side left = Side::Empty;
  Side right = Side::Empty;
  Mood mood = Mood::Idle;
  uint8_t holdPct = 0;   // Hold / BootHold / Warn: how far the hold has got
  uint8_t timePct = 0;   // time left on the request (0: no time bar)
  int8_t pressed = -1;   // 0: the left button is down, 1: the right one
  uint16_t frame = 0;    // animation clock (frames of ANIM_MS)
  uint16_t fx = 0;       // confetti: frames since it started (0: none)
  uint8_t bubble = 0;    // which phrase the speech bubble says
};

constexpr uint32_t ANIM_MS = 40;      // 25 frames a second while animating
constexpr uint16_t FX_FRAMES = 50;    // confetti lasts two seconds
constexpr int BUBBLE_PHRASES = 13;
// Phrases for touch play (indexes into the bubble's phrase list).
constexpr uint8_t BUBBLE_TICKLE = 4;
constexpr uint8_t BUBBLE_HUG = 8;
constexpr uint8_t BUBBLE_NOM = 9;  // 9..11: said in turn when fed
constexpr uint8_t BUBBLE_TAP = 12;  // the quiz on the touch screen

// `touch`: a calibrated touch panel is fitted (buttons instead of hints).
Chrome chromeFor(const Status& st, const UiExtras& ex, bool touch);

// True when the side shows something that moves (it is redrawn every frame).
bool sideAnimates(const Chrome& ch, bool right);

// Draws one side area (SIDE_W x SIDE_H, row-major RGB565).
void renderSide(const Chrome& ch, bool right, uint16_t* buf);

// One row of the time bar (TIMEBAR_W pixels).
void renderTimeBar(const Chrome& ch, uint16_t* row);

// Where a touch landed.
enum class Zone : uint8_t { None, Left, Right, Keeper, Panel };
Zone zoneAt(int x, int y);

// The backup quiz on the panel: which candidate (0 = A) a touch at (x, y)
// is on, or -1 between or outside them (ck_ui.cpp checkScreen: one big
// line each, 15 rows apart from row 12).
int checkChoiceAt(int x, int y);

// A horizontal swipe from (x0, y0) to (x1, y1): -1 to the left, 1 to the
// right, 0 neither (too short, or more up/down than across).
int swipeOf(int x0, int y0, int x1, int y1);
constexpr int SWIPE_MIN_PX = 50;

// Holding a finger still on the Keeper this long is a hug.
constexpr uint32_t HUG_MS = 800;

// The whole picture (TFT_W x TFT_H RGB565), for the simulator and tests.
// lift: how far the Keeper hops (pixels up; negative: hidden behind the panel).
void composeTft(const Canvas& c, const Chrome& ch, float lookX, float lookY, float blink, int lift, uint16_t* out);

// ---------------------------------------------------------------- touch --

// Maps raw touch-controller readings to screen pixels: an affine transform
// from three taps on known targets, so it copes with any panel orientation.
struct TouchCal {
  float a = 0, b = 0, c = 0, d = 0, e = 0, f = 0;  // x = a*rx + b*ry + c; y = d*rx + e*ry + f
  bool valid = false;
};

// The calibration targets (screen pixels): spread out, not in a line.
constexpr int TOUCH_CAL_POINTS = 3;
constexpr int TOUCH_CAL_XY[TOUCH_CAL_POINTS][2] = {{36, 34}, {286, 120}, {110, 212}};
// A fourth tap checks the result.
constexpr int TOUCH_CHECK_XY[2] = {200, 60};
constexpr int TOUCH_CHECK_TOLERANCE = 24;

// raw[i] is where target TOUCH_CAL_XY[i] was tapped. False if the taps are
// too close together or in a line (a mis-tap).
bool solveTouchCal(const int raw[TOUCH_CAL_POINTS][2], TouchCal& out);
void mapTouch(const TouchCal& cal, int rx, int ry, int& x, int& y);

// Turns raw samples (taken every TOUCH_POLL_MS) into clean presses: a touch
// counts after two pressed samples in a row, and ends only after three
// released ones (resistive panels drop out for a moment under a moving
// finger). The position is a running average.
constexpr uint32_t TOUCH_POLL_MS = 15;
struct TouchEvent {
  enum Type : uint8_t { None, Down, Move, Up } type = None;
  int x = 0, y = 0;
};
class TouchFilter {
 public:
  TouchEvent feed(bool pressed, int x, int y);
  bool down() const { return down_; }

 private:
  bool down_ = false;
  int on_ = 0, off_ = 0;
  float x_ = 0, y_ = 0;
};

}  // namespace ck
