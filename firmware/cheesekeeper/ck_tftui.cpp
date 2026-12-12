// Colour-screen layout and the Keeper mascot. See ck_tftui.h.
//
// The Keeper is the same drawing as the app's KeeperPainter
// (lib/widgets/keeper.dart), rasterised here pixel by pixel with 2x2
// supersampling: no graphics library, so the PC simulator draws exactly what
// the device shows.
#include "ck_tftui.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "ck_font.h"

namespace ck {

namespace {

struct Rgb {
  float r, g, b;
};

constexpr Rgb rgb(uint32_t hex) {
  return {static_cast<float>((hex >> 16) & 0xFF), static_cast<float>((hex >> 8) & 0xFF),
          static_cast<float>(hex & 0xFF)};
}

const Rgb kCellar = rgb(0x221B13);
const Rgb kCheddar = rgb(0xFFC83D);
const Rgb kCheddarDeep = rgb(0xE9A62B);
const Rgb kHoleShadow = rgb(0xC98A1E);
const Rgb kCurd = rgb(0xFFE89A);
const Rgb kInk = rgb(0x24190E);
const Rgb kWhite = rgb(0xFFFDF6);
const Rgb kWax = rgb(0xE5473E);

Rgb mix(Rgb a, Rgb b, float t) { return {a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t}; }

struct P {
  float x, y;
};

bool inPolygon(const P* p, int n, float x, float y) {
  bool in = false;
  for (int i = 0, j = n - 1; i < n; j = i++) {
    if ((p[i].y > y) != (p[j].y > y) && x < (p[j].x - p[i].x) * (y - p[i].y) / (p[j].y - p[i].y) + p[i].x) in = !in;
  }
  return in;
}

// Squared distances throughout: no square roots in the per-sample loop.
float dist2Segment(P a, P b, float x, float y) {
  float dx = b.x - a.x, dy = b.y - a.y;
  float t = ((x - a.x) * dx + (y - a.y) * dy) / (dx * dx + dy * dy + 1e-9f);
  t = t < 0 ? 0 : (t > 1 ? 1 : t);
  float px = a.x + t * dx - x, py = a.y + t * dy - y;
  return px * px + py * py;
}

float sq(float v) { return v * v; }

// Quadratic Bezier as a polyline of N + 1 points.
constexpr int N = 12;
void bezier(P a, P c, P b, P* out) {
  for (int i = 0; i <= N; i++) {
    float t = static_cast<float>(i) / N, u = 1 - t;
    out[i] = {u * u * a.x + 2 * u * t * c.x + t * t * b.x, u * u * a.y + 2 * u * t * c.y + t * t * b.y};
  }
}

float dist2Polyline(const P* p, int n, float x, float y) {
  float d = 1e9f;
  for (int i = 0; i + 1 < n; i++) {
    float s = dist2Segment(p[i], p[i + 1], x, y);
    if (s < d) d = s;
  }
  return d;
}

bool inEllipse(float cx, float cy, float rx, float ry, float x, float y) {
  float dx = (x - cx) / rx, dy = (y - cy) / ry;
  return dx * dx + dy * dy <= 1;
}

// Everything that depends only on the mood and the eyes, worked out once
// per drawing rather than once per sample.
struct Scene {
  float w, h, line;
  Mood mood;
  bool joy;      // ^ ^ eyes: happy, purring
  bool squeeze;  // > < eyes: laughing
  bool blush;
  P top[3], front[4];
  struct Hole {
    float cx, cy, rx, ry;
  } holesTop[3], holesFront[3];
  struct Eye {
    float cx, cy, rx, ry;
    float px, py, pr;  // pupil
    float lidY;        // lid edge (only if 0 < lid)
    float lid;
    P curve[N + 1];    // closed / happy / squeezed eye, or the lid edge
    P brow[N + 1];
  } eye[2];
  P mouth[N + 1];
  // Rubber-hose arms: a thick curve from the shoulder to a round mitten.
  struct Arm {
    P curve[N + 1];
    P hand;
    float x0, y0, x1, y1;  // bounding box
  } arm[2];
  float armR, armInnerR, handR;
};

P lerpP(P a, P b, float t) { return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t}; }

Scene makeScene(Mood m, float lookX, float lookY, float blink) {
  Scene s{};
  s.mood = m;
  s.w = KEEPER_W;
  s.h = KEEPER_H;
  const float w = s.w, h = s.h;
  s.line = w * 0.03f;
  auto p = [&](float x, float y) { return P{x * w, y * h}; };
  P a = p(0.06f, 0.36f), b = p(0.95f, 0.62f), c = p(0.95f, 0.92f), d = p(0.06f, 0.92f), e = p(0.32f, 0.10f);
  s.top[0] = a, s.top[1] = e, s.top[2] = b;
  s.front[0] = a, s.front[1] = b, s.front[2] = c, s.front[3] = d;
  const float topHoles[3][4] = {{0.42f, 0.33f, 0.05f, 0.4f}, {0.62f, 0.45f, 0.035f, 0.4f}, {0.30f, 0.24f, 0.025f, 0.4f}};
  const float frontHoles[3][4] = {{0.68f, 0.80f, 0.05f, 1.2f}, {0.86f, 0.74f, 0.03f, 1.2f}, {0.56f, 0.87f, 0.028f, 1.2f}};
  for (int i = 0; i < 3; i++) {
    s.holesTop[i] = {topHoles[i][0] * w, topHoles[i][1] * h, topHoles[i][2] * w, topHoles[i][2] * w * topHoles[i][3]};
    s.holesFront[i] = {frontHoles[i][0] * w, frontHoles[i][1] * h, frontHoles[i][2] * w,
                       frontHoles[i][2] * w * frontHoles[i][3]};
  }

  s.joy = m == Mood::Happy || m == Mood::Purr;
  s.squeeze = m == Mood::Laugh;
  s.blush = m == Mood::Happy || m == Mood::Shy || m == Mood::Laugh || m == Mood::Purr;
  const bool alarmed = m == Mood::Alarmed;
  float baseLid = m == Mood::Shy ? 1.0f : m == Mood::Sleepy ? 0.55f : m == Mood::Thinking ? 0.12f : 0.0f;
  float lid = blink > baseLid ? blink : baseLid;
  float len = sqrtf(lookX * lookX + lookY * lookY);
  if (len > 1) lookX /= len, lookY /= len;
  const P centers[2] = {p(0.235f, 0.60f), p(0.445f, 0.625f)};
  for (int i = 0; i < 2; i++) {
    Scene::Eye& eye = s.eye[i];
    eye.cx = centers[i].x;
    eye.cy = centers[i].y;
    eye.rx = w * (alarmed ? 0.093f : 0.085f);
    eye.ry = h * (alarmed ? 0.14f : 0.125f);
    eye.pr = eye.rx * (alarmed ? 0.3f : 0.5f);
    eye.px = eye.cx + lookX * (eye.rx - eye.pr - s.line * 0.6f);
    eye.py = eye.cy + lookY * (eye.ry - eye.pr - s.line * 0.6f);
    eye.lid = s.joy || s.squeeze ? 0 : lid;
    const float cx = eye.cx, cy = eye.cy, rx = eye.rx, ry = eye.ry;
    if (s.joy) {
      bezier({cx - rx * 0.85f, cy + ry * 0.25f}, {cx, cy - ry * 0.85f}, {cx + rx * 0.85f, cy + ry * 0.25f}, eye.curve);
    } else if (s.squeeze) {
      // > on the left eye, < on the right.
      const float dir = i == 0 ? 1.0f : -1.0f;
      const P k0{cx - rx * 0.6f * dir, cy - ry * 0.45f}, k1{cx + rx * 0.6f * dir, cy}, k2{cx - rx * 0.6f * dir, cy + ry * 0.45f};
      for (int k = 0; k <= N; k++) {
        const float t = static_cast<float>(k) / N;
        eye.curve[k] = t <= 0.5f ? lerpP(k0, k1, t * 2) : lerpP(k1, k2, t * 2 - 1);
      }
    } else if (lid > 0.97f) {
      bezier({cx - rx * 0.85f, cy}, {cx, cy + ry * 0.6f}, {cx + rx * 0.85f, cy}, eye.curve);
    } else {
      eye.lidY = cy - ry + lid * 2 * ry;
      bezier({cx - rx, eye.lidY}, {cx, eye.lidY + ry * 0.12f}, {cx + rx, eye.lidY}, eye.curve);
    }

    // Brows: how far the inner end (towards the nose), the outer end and
    // the whole brow are raised, as fractions of the eye's height.
    float inner = 0, outer = 0, lift = 0;
    if (alarmed || m == Mood::Shy) {
      inner = 0.24f, outer = -0.08f, lift = 0.08f;  // worried
    } else if (s.joy || s.squeeze) {
      inner = 0.04f, outer = 0.04f, lift = 0.14f;
    } else if (m == Mood::Sleepy) {
      inner = -0.05f, outer = -0.22f, lift = -0.08f;
    } else if (m == Mood::Thinking) {
      if (i == 0) {
        inner = 0.08f, outer = 0.2f, lift = 0.16f;
      } else {
        inner = outer = -0.08f, lift = -0.04f;
      }
    }
    const float by = cy - ry * (1.10f + lift);
    const float side = i == 0 ? -1.0f : 1.0f;  // where the outer end is
    const P o{cx + side * rx * 0.75f, by - ry * outer};
    const P n{cx - side * rx * 0.55f, by - ry * inner};
    const P mid{(o.x + n.x) / 2, (o.y < n.y ? o.y : n.y) - ry * (s.joy || s.squeeze ? 0.16f : 0.07f)};
    bezier(o, mid, n, eye.brow);
  }

  P mo = p(0.345f, 0.80f);
  switch (m) {
    case Mood::Happy:
    case Mood::Laugh: {
      const float mw = w * (m == Mood::Laugh ? 0.075f : 0.06f), md = h * (m == Mood::Laugh ? 0.12f : 0.1f);
      bezier({mo.x - mw, mo.y - h * 0.012f}, {mo.x, mo.y + md}, {mo.x + mw, mo.y - h * 0.012f}, s.mouth);
      break;
    }
    case Mood::Purr:
      // :3
      for (int i = 0; i <= N; i++) {
        float t = static_cast<float>(i) / N;
        s.mouth[i] = {mo.x - w * 0.042f + t * w * 0.084f, mo.y + fabsf(sinf(t * 6.2831853f)) * h * 0.028f};
      }
      break;
    case Mood::Thinking:
      for (int i = 0; i <= N; i++) {
        float t = static_cast<float>(i) / N;
        s.mouth[i] = {mo.x - w * 0.028f + t * w * 0.062f, mo.y + h * 0.016f - t * h * 0.012f};
      }
      break;
    default:
      bezier({mo.x - w * 0.04f, mo.y}, {mo.x, mo.y + h * 0.045f}, {mo.x + w * 0.04f, mo.y}, s.mouth);
      break;
  }

  // Arms, posed like the app's Keeper. At rest the hands are behind the
  // panel; they show when raised, over the eyes or on the cheeks.
  P hl = p(0.0f, 0.86f), hr = p(1.0f, 0.89f);
  switch (m) {
    case Mood::Happy: hl = p(0.05f, 0.42f), hr = p(0.95f, 0.46f); break;
    case Mood::Shy: hl = centers[0], hr = centers[1]; break;
    case Mood::Alarmed: hl = p(0.12f, 0.74f), hr = p(0.56f, 0.78f); break;
    case Mood::Laugh: hl = p(0.22f, 0.86f), hr = p(0.50f, 0.87f); break;
    case Mood::Thinking: hr = p(0.40f, 0.87f); break;
    default: break;
  }
  const P shoulders[2] = {p(0.075f, 0.70f), p(0.93f, 0.78f)};
  s.armR = w * 0.033f;
  s.armInnerR = w * 0.0195f;
  s.handR = w * 0.047f;
  for (int i = 0; i < 2; i++) {
    Scene::Arm& arm = s.arm[i];
    const P sh = shoulders[i];
    arm.hand = i == 0 ? hl : hr;
    const float vx = arm.hand.x - sh.x, vy = arm.hand.y - sh.y, l = sqrtf(vx * vx + vy * vy) + 1e-6f;
    float nx = -vy / l, ny = vx / l;  // bow outwards and down
    const float outward = i == 0 ? -1.0f : 1.0f;
    if (ny < 0 || (ny == 0 && nx * outward < 0)) nx = -nx, ny = -ny;
    bezier(sh, {sh.x + vx / 2 + nx * l * 0.22f, sh.y + vy / 2 + ny * l * 0.22f}, arm.hand, arm.curve);
    arm.x0 = arm.y0 = 1e9f;
    arm.x1 = arm.y1 = -1e9f;
    for (const P& q : arm.curve) {
      arm.x0 = fminf(arm.x0, q.x), arm.y0 = fminf(arm.y0, q.y);
      arm.x1 = fmaxf(arm.x1, q.x), arm.y1 = fmaxf(arm.y1, q.y);
    }
    const float pad = s.handR + 1;
    arm.x0 -= pad, arm.y0 -= pad, arm.x1 += pad, arm.y1 += pad;
  }
  return s;
}

Rgb holeColor(const Scene::Hole& o, float x, float y, bool* in) {
  *in = inEllipse(o.cx, o.cy, o.rx, o.ry, x, y);
  if (!*in) return kCellar;
  // A darker crescent at the top left gives the hole its depth.
  return inEllipse(o.cx + o.rx * 0.32f, o.cy + o.ry * 0.4f, o.rx, o.ry, x, y) ? kCheddarDeep : kHoleShadow;
}

const Rgb kTear = rgb(0x8FD3FF);

// The wedge and the face.
Rgb body(const Scene& s, float x, float y) {
  const float w = s.w, h = s.h, line = s.line;
  Rgb col = kCellar;
  // Shadow on the board.
  if (inEllipse(0.5f * w, 0.95f * h, 0.43f * w, 0.0325f * h, x, y)) col = mix(kCellar, rgb(0), 0.3f);

  if (inPolygon(s.top, 3, x, y)) {
    col = kCurd;
    for (const auto& o : s.holesTop) {
      bool in;
      Rgb hc = holeColor(o, x, y, &in);
      if (in) col = hc;
    }
  }
  if (inPolygon(s.front, 4, x, y)) {
    col = kCheddar;
    for (const auto& o : s.holesFront) {
      bool in;
      Rgb hc = holeColor(o, x, y, &in);
      if (in) col = hc;
    }
  }
  // Outlines of both faces.
  for (int i = 0; i < 3; i++) {
    if (dist2Segment(s.top[i], s.top[(i + 1) % 3], x, y) < sq(line / 2)) return kInk;
  }
  for (int i = 0; i < 4; i++) {
    if (dist2Segment(s.front[i], s.front[(i + 1) % 4], x, y) < sq(line / 2)) col = kInk;
  }

  // Eyes.
  const float eyeLine = line * 0.95f;
  for (const auto& e : s.eye) {
    if (fabsf(x - e.cx) > e.rx + line || fabsf(y - e.cy) > e.ry + line) continue;
    if (s.joy || s.squeeze || e.lid > 0.97f) {
      if (dist2Polyline(e.curve, N + 1, x, y) < sq(eyeLine / 2)) col = kInk;
      continue;
    }
    float dx = (x - e.cx) / e.rx, dy = (y - e.cy) / e.ry;
    float r = sqrtf(dx * dx + dy * dy);
    if (r <= 1) {
      col = kWhite;
      if (sq(x - e.px) + sq(y - e.py) <= sq(e.pr)) {
        col = kInk;
        if (sq(x - (e.px - e.pr * 0.35f)) + sq(y - (e.py - e.pr * 0.38f)) <= sq(e.pr * 0.32f)) col = kWhite;
      }
      if (e.lid > 0) {
        if (y < e.lidY) col = kCheddar;
        if (dist2Polyline(e.curve, N + 1, x, y) < sq(eyeLine / 2)) col = kInk;
      }
    }
    float mr = e.rx < e.ry ? e.rx : e.ry;
    if (fabsf(r - 1) * mr < eyeLine / 2) col = kInk;
  }
  // Brows, and tears of laughter.
  for (const auto& e : s.eye) {
    if (fabsf(x - e.cx) > e.rx * 1.45f || y < e.cy - e.ry * 1.8f || y > e.cy + e.ry * 0.5f) continue;
    if (y < e.cy - e.ry * 0.75f && dist2Polyline(e.brow, N + 1, x, y) < sq(line * 0.4f)) col = kInk;
    if (s.squeeze) {
      const float tx = e.cx + (e.cx < 0.34f * w ? -1.25f : 1.25f) * e.rx;
      if (inEllipse(tx, e.cy + e.ry * 0.2f, w * 0.02f, w * 0.026f, x, y)) col = kTear;
    }
  }

  // Mouth and blush live in the lower middle of the face.
  if (y < 0.74f * h || x < 0.10f * w || x > 0.60f * w) return col;

  // Blush when pleased or bashful.
  if (s.blush) {
    if (inEllipse(0.17f * w, 0.79f * h, 0.04f * w, 0.0225f * h, x, y) ||
        inEllipse(0.52f * w, 0.81f * h, 0.04f * w, 0.0225f * h, x, y))
      col = mix(col, kWax, 0.35f);
  }

  // Mouth.
  const float mx = 0.345f * w, my = 0.80f * h;
  switch (s.mood) {
    case Mood::Happy:
    case Mood::Laugh:
      if (inPolygon(s.mouth, N + 1, x, y)) col = kInk;
      break;
    case Mood::Alarmed:
      if (inEllipse(mx, my + h * 0.012f, w * 0.0225f, h * 0.0325f, x, y)) col = kInk;
      break;
    case Mood::Sleepy:
      if (inEllipse(mx, my + h * 0.01f, w * 0.014f, h * 0.016f, x, y)) col = kInk;
      break;
    default:
      if (dist2Polyline(s.mouth, N + 1, x, y) < sq(line * 0.85f / 2)) col = kInk;
      break;
  }
  return col;
}

Rgb sample(const Scene& s, float x, float y) {
  Rgb col = body(s, x, y);
  // Arms in front (hands over the eyes, on the cheeks, in the air).
  for (const auto& a : s.arm) {
    if (x < a.x0 || x > a.x1 || y < a.y0 || y > a.y1) continue;
    const float d2 = dist2Polyline(a.curve, N + 1, x, y);
    if (d2 < sq(s.armR)) col = d2 < sq(s.armInnerR) ? kCheddar : kInk;
    const float h2 = sq(x - a.hand.x) + sq(y - a.hand.y);
    if (h2 <= sq(s.handR)) col = h2 <= sq(s.handR - s.line * 0.4f) ? kCurd : kInk;
  }
  return col;
}


// ------------------------------------------------------------- the sides --

const Rgb kChive = rgb(0x9DCB6A);
const Rgb kChiveDeep = rgb(0x6A9443);
const Rgb kChiveLight = rgb(0xCDEBA8);
const Rgb kWaxDeep = rgb(0xA3302A);
const Rgb kCheddarLip = rgb(0xC98A1E);
const Rgb kParchment = rgb(0xC9B894);
const Rgb kRindHigh = rgb(0x3B3024);
const Rgb kRindEdge = rgb(0x574833);
const Rgb kVein = rgb(0x8DB0CF);

uint16_t pack(Rgb c) {
  auto ch = [](float v) { return static_cast<uint8_t>(v < 0 ? 0 : v > 255 ? 255 : v + 0.5f); };
  return rgb565(ch(c.r), ch(c.g), ch(c.b));
}

bool inRoundRect(float x, float y, float x0, float y0, float w, float h, float r) {
  if (x < x0 || y < y0 || x >= x0 + w || y >= y0 + h) return false;
  const float cx = x < x0 + r ? x0 + r : (x > x0 + w - r ? x0 + w - r : x);
  const float cy = y < y0 + r ? y0 + r : (y > y0 + h - r ? y0 + h - r : y);
  return sq(x - cx) + sq(y - cy) <= r * r;
}

const uint8_t* glyphOf(char ch) {
  unsigned c = static_cast<uint8_t>(ch);
  if (c < 0x20 || c > 0x80) c = '?';
  return FONT5X7[c - 0x20];
}

int textW(const char* s, int scale) { return (static_cast<int>(strlen(s)) * 6 - 1) * scale; }

// Is (x, y) on a lit pixel of s, drawn in the 5x7 font at `scale` from (x0, y0)?
bool textHit(const char* s, float x0, float y0, int scale, float x, float y) {
  if (s == nullptr || x < x0 || y < y0) return false;
  const int row = static_cast<int>((y - y0) / scale);
  const int col = static_cast<int>((x - x0) / scale);
  if (row >= 8) return false;
  const int ch = col / 6, cc = col % 6;
  if (cc >= 5 || ch >= static_cast<int>(strlen(s))) return false;
  return (glyphOf(s[ch])[cc] >> row) & 1;
}

// A word centred on x = cx.
bool centredText(const char* s, float cx, float y0, int scale, float x, float y) {
  return s != nullptr && textHit(s, cx - textW(s, scale) / 2.0f, y0, scale, x, y);
}

enum class Icon : uint8_t { None, Check, Cross, Next, Back, Ring, Bang };

// What one side looks like, worked out once per drawing.
struct SideScene {
  Side kind = Side::Empty;
  bool right = false;
  // A touch button: its face, the lip under it (thinner when pushed in).
  bool button = false;
  float faceY = 6, faceH = 74, lip = 6;
  Rgb face{}, lipColour{}, fg{};
  Icon icon = Icon::None;
  const char* label = nullptr;
  float hold = 0;    // 0..1
  float pulse = 0;   // 0..1, BOOT hint
  float zzz = 0;     // 0..1, the dozing animation's phase
  float hearts = 0;  // 0..1, the purring animation's phase
  float bob = 0;     // 0..1, the snack's bobbing phase
  const char* line1 = nullptr;
  const char* line2 = nullptr;
};

constexpr float BTN_X = 8, BTN_W = 78, BTN_R = 16;
constexpr float ICON_CX = 47;

const char* const BUBBLES[BUBBLE_PHRASES][2] = {
    {"Hi!", "Cheese"}, {"Gouda", "day!"}, {"Brie", "safe!"}, {"Feta-", "stic!"},
    {"Hehe!", "Tickly"}, {"Say", "cheese"}, {"All", "safe!"}, {"Grate", "to see"},
    {"Aww,", "hug!"},    {"Nom", "nom!"},   {"Yum!", "Gouda"}, {"More", "cheese?"},
    {"Tap", "a word"},
};

SideScene makeSide(const Chrome& ch, bool right) {
  SideScene s;
  s.kind = right ? ch.right : ch.left;
  s.right = right;
  if (s.kind == Side::Hold || s.kind == Side::BootHold) s.hold = ch.holdPct / 100.0f;
  const bool pushed = ch.pressed == (right ? 1 : 0);
  auto button = [&](Rgb face, Rgb lip, Rgb fg, Icon icon, const char* label) {
    s.button = true;
    s.face = face, s.lipColour = lip, s.fg = fg, s.icon = icon, s.label = label;
    if (pushed) s.faceY = 10, s.lip = 2;
  };
  switch (s.kind) {
    case Side::No: button(kWax, kWaxDeep, kWhite, Icon::Cross, "NO"); break;
    case Side::Ok: button(kChive, kChiveDeep, kInk, Icon::Check, "OK"); break;
    case Side::Sign: button(kChive, kChiveDeep, kInk, Icon::Check, "SIGN"); break;
    case Side::Pair: button(kChive, kChiveDeep, kInk, Icon::Check, "PAIR"); break;
    case Side::Erase: button(kWax, kWaxDeep, kWhite, Icon::Bang, "ERASE"); break;
    case Side::Hold: button(kChive, kChiveDeep, kInk, Icon::Ring, "HOLD"); break;
    case Side::Done: button(kChive, kChiveDeep, kInk, Icon::Check, "DONE"); break;
    case Side::Next: button(kCheddar, kCheddarLip, kInk, Icon::Next, "NEXT"); break;
    case Side::Words: button(kCheddar, kCheddarLip, kInk, Icon::Back, "WORDS"); break;
    case Side::BootPress:
      s.pulse = (ch.frame % 30) / 30.0f;
      break;
    case Side::Zzz:
      s.zzz = (ch.frame % 75) / 75.0f;
      break;
    case Side::Hearts:
      s.hearts = (ch.frame % 50) / 50.0f;
      break;
    case Side::Snack:
      s.bob = (ch.frame % 40) / 40.0f;
      break;
    case Side::Bubble:
      s.line1 = BUBBLES[ch.bubble % BUBBLE_PHRASES][0];
      s.line2 = BUBBLES[ch.bubble % BUBBLE_PHRASES][1];
      break;
    default:
      break;
  }
  return s;
}

// The icon on a button, centred on (cx, cy), about 32 pixels across.
bool iconHit(const SideScene& s, float cx, float cy, float x, float y, float* ringAlpha) {
  const float k = 15, w2 = sq(3.2f);
  auto seg = [&](float ax, float ay, float bx, float by) {
    return dist2Segment({cx + ax * k, cy + ay * k}, {cx + bx * k, cy + by * k}, x, y) <= w2;
  };
  switch (s.icon) {
    case Icon::Check:
      return seg(-0.62f, 0.02f, -0.18f, 0.46f) || seg(-0.18f, 0.46f, 0.66f, -0.48f);
    case Icon::Cross:
      return seg(-0.5f, -0.5f, 0.5f, 0.5f) || seg(0.5f, -0.5f, -0.5f, 0.5f);
    case Icon::Next: {
      const P t[3] = {{cx - 0.45f * k, cy - 0.65f * k}, {cx - 0.45f * k, cy + 0.65f * k}, {cx + 0.65f * k, cy}};
      return inPolygon(t, 3, x, y);
    }
    case Icon::Back: {
      const P t[3] = {{cx + 0.45f * k, cy - 0.65f * k}, {cx + 0.45f * k, cy + 0.65f * k}, {cx - 0.65f * k, cy}};
      return inPolygon(t, 3, x, y);
    }
    case Icon::Bang:
      return seg(0, -0.75f, 0, 0.2f) || sq(x - cx) + sq(y - (cy + 0.68f * k)) <= sq(3.6f);
    case Icon::Ring: {
      // A ring that fills clockwise from the top as the hold goes on, and a
      // dot in the middle: "keep your finger here".
      const float r = sqrtf(sq(x - cx) + sq(y - cy));
      if (r <= 4.5f) return true;
      if (r < 11.5f || r > 16.5f) return false;
      float a = atan2f(x - cx, cy - y) / (2 * 3.14159265f);  // 0 at the top, clockwise
      if (a < 0) a += 1;
      *ringAlpha = a <= s.hold ? 1.0f : 0.35f;
      return true;
    }
    default:
      return false;
  }
}

Rgb buttonSample(const SideScene& s, float x, float y) {
  Rgb col = kCellar;
  const float y0 = s.faceY;
  // The lip: the button's side, seen below its face.
  if (inRoundRect(x, y, BTN_X, y0 + s.lip, BTN_W, s.faceH, BTN_R)) col = s.lipColour;
  if (!inRoundRect(x, y, BTN_X, y0, BTN_W, s.faceH, BTN_R)) return col;
  col = s.face;
  // A held button fills up from the bottom.
  if (s.hold > 0 && y >= y0 + s.faceH * (1 - s.hold)) col = mix(s.face, kChiveLight, 0.75f);
  // A soft highlight along the top edge makes it look like a sweet.
  if (y < y0 + 5 && inRoundRect(x, y, BTN_X + 6, y0 + 2, BTN_W - 12, 6, 3)) col = mix(col, kWhite, 0.35f);
  float ringAlpha = 1;
  if (iconHit(s, ICON_CX, y0 + 27, x, y, &ringAlpha)) return mix(col, s.fg, ringAlpha);
  if (centredText(s.label, ICON_CX, y0 + 50, 2, x, y)) return s.fg;
  return col;
}

// Without a touch panel: a BOOT key, how to use it, and (holding) progress.
Rgb bootSample(const SideScene& s, float x, float y) {
  Rgb col = kCellar;
  const float kx = 20, ky = 8, kw = 54, kh = 44, kr = 10;
  if (s.kind == Side::BootPress && s.pulse > 0) {
    // A ring spreading out from the key: "press me".
    const float d = 2 + s.pulse * 10;
    if (inRoundRect(x, y, kx - d, ky - d, kw + 2 * d, kh + 2 * d, kr + d) &&
        !inRoundRect(x, y, kx - d + 2, ky - d + 2, kw + 2 * d - 4, kh + 2 * d - 4, kr + d - 2)) {
      col = mix(kCellar, kCheddar, 1 - s.pulse);
    }
  }
  if (inRoundRect(x, y, kx, ky + 4, kw, kh, kr)) col = kRindEdge;  // the key's side
  if (inRoundRect(x, y, kx, ky, kw, kh, kr)) {
    col = inRoundRect(x, y, kx + 2, ky + 2, kw - 4, kh - 4, kr - 2) ? kRindHigh : kCheddar;
    if (centredText("BOOT", ICON_CX, ky + 15, 2, x, y)) col = kCheddar;
  }
  if (s.kind == Side::BootHold) {
    if (inRoundRect(x, y, 12, 62, 70, 7, 3)) col = x < 12 + 70 * s.hold ? kChive : kRindHigh;
    if (centredText("HOLD", ICON_CX, 75, 2, x, y)) col = kCheddar;
  } else if (centredText("PRESS", ICON_CX, 66, 2, x, y)) {
    col = kCheddar;
  }
  return col;
}

Rgb waitSample(float x, float y) {
  // A clock: "or just wait, and it is a no".
  const float cx = ICON_CX, cy = 26, r = sqrtf(sq(x - cx) + sq(y - cy));
  if (r >= 13 && r <= 16.5f) return kParchment;
  if (dist2Segment({cx, cy}, {cx, cy - 10}, x, y) <= sq(1.8f)) return kParchment;
  if (dist2Segment({cx, cy}, {cx + 7, cy + 3}, x, y) <= sq(1.8f)) return kParchment;
  if (centredText("WAIT", cx, 52, 2, x, y)) return kParchment;
  if (centredText("= NO", cx, 70, 2, x, y)) return kParchment;
  return kCellar;
}

Rgb zzzSample(const SideScene& s, float x, float y) {
  // Three Zs drifting up and away from the Keeper's head.
  for (int i = 0; i < 3; i++) {
    float p = s.zzz + i / 3.0f;
    if (p >= 1) p -= 1;
    const int scale = 2 + (i == 2);
    const float zx = 10 + p * 46 + i * 4, zy = 70 - p * 62;
    if (textHit("Z", zx, zy, scale, x, y)) return mix(kCellar, kVein, sinf(p * 3.14159265f));
  }
  return kCellar;
}

Rgb bubbleSample(const SideScene& s, float x, float y) {
  // A speech bubble with its tail towards the Keeper.
  const float bx = s.right ? 10.0f : 4.0f, by = 10, bw = 80, bh = 56;
  P t[3];
  if (s.right) {
    t[0] = {12, 34}, t[1] = {12, 52}, t[2] = {1, 54};
  } else {
    t[0] = {SIDE_W - 12.0f, 34}, t[1] = {SIDE_W - 12.0f, 52}, t[2] = {SIDE_W - 1.0f, 54};
  }
  const bool in = inRoundRect(x, y, bx, by, bw, bh, 14) || inPolygon(t, 3, x, y);
  if (!in) return kCellar;
  const float cx = bx + bw / 2;
  if (centredText(s.line1, cx, by + 9, 2, x, y) || centredText(s.line2, cx, by + 30, 2, x, y)) return kInk;
  return kWhite;
}

Rgb heartsSample(const SideScene& s, float x, float y) {
  // Hearts rising beside the Keeper: it is being stroked.
  static const Rgb kHeart = rgb(0xFF6B8B);
  for (int i = 0; i < 3; i++) {
    float p = s.hearts + i / 3.0f;
    if (p >= 1) p -= 1;
    const float size = i == 1 ? 10.0f : 7.5f;
    const float drift = p * 30 + 5 * sinf(p * 9 + i);
    const float hx = s.right ? 18 + drift : SIDE_W - 18 - drift, hy = 80 - p * 66;
    // A heart: (u^2 + v^2 - 1)^3 <= u^2 v^3, with v pointing up.
    const float u = (x - hx) / size, v = (hy - y) / size;
    const float a = u * u + v * v - 1;
    if (a * a * a <= u * u * v * v * v) return mix(kCellar, kHeart, 0.15f + 0.85f * sinf(p * 3.14159265f));
  }
  return kCellar;
}

Rgb snackSample(const SideScene& s, float x, float y) {
  // A cheese wedge bobbing beside the Keeper, with "TAP!" under it.
  const float dy = 4 * sinf(s.bob * 2 * 3.14159265f);
  const float yy = y - dy;
  const P top[3] = {{22, 50}, {72, 50}, {62, 33}};
  const P front[4] = {{22, 50}, {72, 50}, {72, 69}, {22, 69}};
  struct Hole {
    float x, y, r;
  };
  static const Hole holes[] = {{34, 60, 4.5f}, {52, 57, 3.2f}, {63, 64, 2.6f}, {55, 43, 2.6f}};
  const bool onTop = inPolygon(top, 3, x, yy), onFront = inPolygon(front, 4, x, yy);
  if (onTop || onFront) {
    for (const Hole& h : holes) {
      if (sq(x - h.x) + sq(yy - h.y) <= sq(h.r)) return kHoleShadow;
    }
    return onTop ? kCurd : (yy > 66 ? kCheddarDeep : kCheddar);
  }
  if (centredText("TAP!", ICON_CX, 76, 2, x, y)) return mix(kCellar, kCurd, 0.55f + 0.45f * sinf(s.bob * 6.2831853f));
  return kCellar;
}

Rgb warnSample(const Chrome& ch, float x, float y) {
  const P t[3] = {{ICON_CX, 8}, {84, 70}, {10, 70}};
  Rgb col = kCellar;
  if (inPolygon(t, 3, x, y)) {
    col = kWax;
    if (dist2Segment({ICON_CX, 30}, {ICON_CX, 50}, x, y) <= sq(3.5f) ||
        sq(x - ICON_CX) + sq(y - 60) <= sq(3.8f))
      col = kWhite;
  }
  if (ch.holdPct > 0 && inRoundRect(x, y, 12, 78, 70, 7, 3)) col = x < 12 + 70 * ch.holdPct / 100.0f ? kWax : kRindHigh;
  return col;
}

Rgb sideSample(const SideScene& s, const Chrome& ch, float x, float y) {
  if (s.button) return buttonSample(s, x, y);
  switch (s.kind) {
    case Side::BootPress:
    case Side::BootHold: return bootSample(s, x, y);
    case Side::WaitNo: return waitSample(x, y);
    case Side::Zzz: return zzzSample(s, x, y);
    case Side::Bubble: return bubbleSample(s, x, y);
    case Side::Hearts: return heartsSample(s, x, y);
    case Side::Snack: return snackSample(s, x, y);
    case Side::Warn: return warnSample(ch, x, y);
    default: return kCellar;
  }
}

// Cheap pseudo-random numbers for the confetti: the same every frame.
float hashf(uint32_t n) {
  n = (n ^ 61) ^ (n >> 16);
  n *= 9;
  n ^= n >> 4;
  n *= 0x27d4eb2d;
  n ^= n >> 15;
  return (n & 0xFFFF) / 65535.0f;
}

// Confetti bursting out from the Keeper and falling, over the side's picture.
void confetti(const Chrome& ch, bool right, uint16_t* buf) {
  static const uint16_t colours[] = {TFT_CHEDDAR, TFT_CHIVE, TFT_WAX, rgb565(0x8D, 0xB0, 0xCF), TFT_CURD, TFT_BRIE};
  const float t = ch.fx * (ANIM_MS / 1000.0f);
  for (uint32_t i = 0; i < 22; i++) {
    const uint32_t seed = i * 7 + (right ? 1000 : 0);
    const float x0 = right ? 2 : SIDE_W - 3.0f, y0 = 30 + 30 * hashf(seed);
    const float vx = (right ? 1 : -1) * (35 + 120 * hashf(seed + 1));
    const float vy = -(70 + 150 * hashf(seed + 2));
    const float delay = 0.25f * hashf(seed + 3);
    const float tt = t - delay;
    if (tt <= 0) continue;
    const int px = static_cast<int>(x0 + vx * tt);
    const int py = static_cast<int>(y0 + vy * tt + 190 * tt * tt);
    // Tumbling: the piece turns between wide and tall.
    const bool flat = ((ch.fx + i) / 3) % 2 == 0;
    const int w = flat ? 5 : 3, h = flat ? 3 : 5;
    const uint16_t colour = colours[i % (sizeof(colours) / sizeof(colours[0]))];
    for (int yy = py; yy < py + h; yy++) {
      if (yy < 0 || yy >= SIDE_H) continue;
      for (int xx = px; xx < px + w; xx++) {
        if (xx >= 0 && xx < SIDE_W) buf[yy * SIDE_W + xx] = colour;
      }
    }
  }
}

}  // namespace

Mood moodFor(const Status& st, const UiExtras& ex) {
  if (st.faulted || ex.resetHoldMsLeft > 0) return Mood::Alarmed;
  switch (st.prompt) {
    case Prompt::Sign:
      return st.payee == Payee::Lookalike || st.highFee ? Mood::Alarmed : Mood::Watching;
    case Prompt::Address:
      return Mood::Happy;
    case Prompt::Erase:
      return Mood::Alarmed;
    case Prompt::Pair:
    case Prompt::Policy:
      return Mood::Watching;
    case Prompt::Backup:
      return Mood::Shy;  // the Keeper does not peek at your words
    case Prompt::Check:
      return Mood::Thinking;
    case Prompt::None:
      break;
  }
  if (st.notice != nullptr && st.noticeAgeMs < NOTICE_MS) {
    static const struct {
      const char* code;
      Mood mood;
    } kNotices[] = {
        {"signed", Mood::Happy},           {"paired", Mood::Happy},          {"policy_set", Mood::Happy},
        {"cooling_started", Mood::Sleepy}, {"cooling_off", Mood::Sleepy},    {"button_timeout", Mood::Sleepy},
        {"cancelled", Mood::Sleepy},       {"user_refused", Mood::Sleepy},
    };
    for (const auto& n : kNotices) {
      if (strcmp(st.notice, n.code) == 0) return n.mood;
    }
    return Mood::Alarmed;  // erased, wiped, refused, denied, errors
  }
  if (st.lockedMs > 0) return Mood::Alarmed;
  if (!st.connected) return Mood::Sleepy;  // dozing until the phone comes
  return Mood::Idle;
}

InkSet inkSetFor(Mood m) {
  switch (m) {
    case Mood::Alarmed:
      return {TFT_WAX, TFT_BRIE, rgb565(0xFF, 0x7E, 0x70), TFT_BRIE, rgb565(0xFF, 0xA0, 0x94)};
    case Mood::Happy:
      return {TFT_CHIVE, TFT_INK, TFT_CHIVE, TFT_BRIE, rgb565(0xC4, 0xE5, 0x9F)};
    default:
      return {TFT_CHEDDAR, TFT_INK, TFT_CHEDDAR, TFT_BRIE, TFT_CURD};
  }
}

uint16_t inkFor(Mood m) { return inkSetFor(m).accent; }

void defaultLook(Mood m, float& x, float& y) {
  x = 0, y = 0;
  switch (m) {
    case Mood::Watching:
      y = 0.7f;
      break;
    case Mood::Thinking:
      x = 0.75f, y = -0.65f;
      break;
    case Mood::Sleepy:
      y = 0.5f;
      break;
    default:
      break;
  }
}

void keeperEyeBox(int& x0, int& y0, int& x1, int& y1) {
  // Both eyes at their largest (alarmed), plus the outline.
  x0 = static_cast<int>(KEEPER_W * (0.235f - 0.093f - 0.04f));
  x1 = static_cast<int>(KEEPER_W * (0.445f + 0.093f + 0.04f)) + 1;
  y0 = static_cast<int>(KEEPER_H * (0.60f - 0.14f - 0.04f));
  y1 = static_cast<int>(KEEPER_H * (0.625f + 0.14f + 0.04f)) + 1;
}

void keeperLookAt(int x, int y, int lift, float& lookX, float& lookY) {
  // From between the eyes, on the screen; full sideways glance from 110
  // pixels away.
  const float ex = KEEPER_X + KEEPER_W * 0.34f, ey = KEEPER_Y - lift + KEEPER_H * 0.61f;
  const float dx = x - ex, dy = y - ey, d = sqrtf(dx * dx + dy * dy);
  if (d < 1) {
    lookX = lookY = 0;
    return;
  }
  const float k = (d < 110 ? d / 110 : 1) / d;
  lookX = dx * k, lookY = dy * k;
}

void StrokeDetector::start(int x) {
  lastX_ = x;
  dir_ = flips_ = since_ = 0;
}

bool StrokeDetector::move(int x) {
  const int dx = x - lastX_;
  if (dx > 1 || dx < -1) {
    const int dir = dx > 0 ? 1 : -1;
    if (dir_ != 0 && dir != dir_) {
      if (since_ >= STROKE_MIN_PX) flips_++;
      since_ = 0;
    }
    dir_ = dir;
    since_ += dx > 0 ? dx : -dx;
    lastX_ = x;
  }
  return flips_ >= 2;
}

bool PokeCounter::poke(uint32_t now) {
  if (count_ > 0 && now - last_ > TICKLE_MS) count_ = 0;
  last_ = now;
  if (++count_ < 3) return false;
  count_ = 0;
  return true;
}

void renderKeeper(uint16_t* buf, int rows, Mood m, float lookX, float lookY, float blink, int x0, int y0, int x1,
                  int y1) {
  if (rows > KEEPER_H) rows = KEEPER_H;
  if (y1 > rows) y1 = rows;
  if (x1 > KEEPER_W) x1 = KEEPER_W;
  const Scene s = makeScene(m, lookX, lookY, blink);
  for (int y = y0; y < y1; y++) {
    for (int x = x0; x < x1; x++) {
      Rgb acc{0, 0, 0};
      for (int sy = 0; sy < 2; sy++) {
        for (int sx = 0; sx < 2; sx++) {
          Rgb c = sample(s, x + 0.25f + 0.5f * sx, y + 0.25f + 0.5f * sy);
          acc.r += c.r, acc.g += c.g, acc.b += c.b;
        }
      }
      buf[y * KEEPER_W + x] = rgb565(static_cast<uint8_t>(acc.r / 4 + 0.5f), static_cast<uint8_t>(acc.g / 4 + 0.5f),
                                     static_cast<uint8_t>(acc.b / 4 + 0.5f));
    }
  }
}

void frameRow(const Canvas& c, int y, const InkSet& ink, uint16_t* out) {
  uint16_t on, off = TFT_RIND;
  switch (c.rowStyle(y)) {
    case RowStyle::Bar: on = ink.bar, off = ink.barText; break;
    case RowStyle::Accent: on = ink.accent; break;
    case RowStyle::Foot: on = ink.foot; break;
    default: on = ink.body; break;
  }
  const uint8_t* col = c.px[y >> 3];
  const uint8_t bit = static_cast<uint8_t>(1u << (y & 7));
  for (int x = 0; x < SCREEN_W; x++) {
    const uint16_t v = (col[x] & bit) ? on : off;
    out[2 * x] = v;
    out[2 * x + 1] = v;
  }
}

bool panelPixel(int x, int y, bool* edge) {
  constexpr int R = 12;  // corner radius
  if (x < PANEL_X || y < PANEL_Y || x >= PANEL_X + PANEL_W || y >= PANEL_Y + PANEL_H) return false;
  // Distance from the nearest corner centre, if in a corner square.
  int cx = x < PANEL_X + R ? PANEL_X + R : (x >= PANEL_X + PANEL_W - R ? PANEL_X + PANEL_W - R - 1 : x);
  int cy = y < PANEL_Y + R ? PANEL_Y + R : (y >= PANEL_Y + PANEL_H - R ? PANEL_Y + PANEL_H - R - 1 : y);
  int dx = x - cx, dy = y - cy;
  int d2 = dx * dx + dy * dy;
  if (d2 > R * R) return false;
  bool onEdge = x < PANEL_X + 2 || y < PANEL_Y + 2 || x >= PANEL_X + PANEL_W - 2 || y >= PANEL_Y + PANEL_H - 2 ||
                d2 > (R - 2) * (R - 2);
  if (edge) *edge = onEdge;
  return true;
}

// ------------------------------------------------------------- the sides --

Chrome chromeFor(const Status& st, const UiExtras& ex, bool touch) {
  Chrome ch;
  ch.mood = moodFor(st, ex);
  if (st.faulted) {
    ch.left = ch.right = Side::Warn;
    return ch;
  }
  if (ex.resetHoldMsLeft > 0) {
    // The screen shows the reset hold for its last 8.5 seconds.
    constexpr uint32_t span = 8500;
    const uint32_t left = ex.resetHoldMsLeft > span ? span : ex.resetHoldMsLeft;
    ch.left = ch.right = Side::Warn;
    ch.holdPct = static_cast<uint8_t>(100 - left * 100 / span);
    return ch;
  }
  auto pct = [](uint32_t part, uint32_t whole) {
    if (whole == 0) return static_cast<uint8_t>(0);
    const uint32_t p = static_cast<uint32_t>((static_cast<uint64_t>(part) * 100 + whole - 1) / whole);
    return static_cast<uint8_t>(p > 100 ? 100 : (p == 0 ? 1 : p));
  };
  const uint32_t total = st.promptMsLeft + st.promptElapsedMs;
  const Side no = touch ? Side::No : Side::WaitNo;
  switch (st.prompt) {
    case Prompt::Sign:
      ch.left = no;
      if (st.holdMs > 0) {
        ch.right = touch ? Side::Hold : Side::BootHold;
        if (st.holdMsLeft > 0) {
          const uint32_t left = st.holdMsLeft < st.holdMs ? st.holdMsLeft : st.holdMs;
          ch.holdPct = static_cast<uint8_t>((st.holdMs - left) * 100 / st.holdMs);
        }
      } else {
        ch.right = touch ? Side::Sign : Side::BootPress;
      }
      ch.timePct = pct(st.promptMsLeft, total);
      break;
    case Prompt::Pair:
      ch.left = no;
      ch.right = touch ? Side::Pair : Side::BootPress;
      ch.timePct = pct(st.promptMsLeft, total);
      break;
    case Prompt::Erase:
      ch.left = no;
      ch.right = touch ? Side::Erase : Side::BootPress;
      ch.timePct = pct(st.promptMsLeft, total);
      break;
    case Prompt::Policy:
      ch.left = no;
      ch.right = touch ? Side::Ok : Side::BootPress;
      ch.timePct = pct(st.promptMsLeft, total);
      break;
    case Prompt::Address:
      ch.right = touch ? Side::Done : Side::BootPress;
      ch.timePct = pct(st.promptMsLeft, SHOW_MS);
      break;
    case Prompt::Backup:
      ch.right = touch ? Side::Next : Side::BootPress;
      break;
    case Prompt::Check:
      if (touch) {
        ch.left = Side::Words;
        if (st.choices != nullptr) {  // the answer is tapped on the panel
          ch.right = Side::Bubble;
          ch.bubble = BUBBLE_TAP;
        }
      }
      break;
    case Prompt::None: {
      const bool notice = st.notice != nullptr && st.noticeAgeMs < NOTICE_MS;
      if (!notice && st.lockedMs == 0 && ch.mood == Mood::Sleepy) ch.right = Side::Zzz;
      break;
    }
  }
  return ch;
}

bool sideAnimates(const Chrome& ch, bool right) {
  const Side s = right ? ch.right : ch.left;
  return ch.fx > 0 || s == Side::BootPress || s == Side::Zzz || s == Side::Hearts || s == Side::Snack;
}

void renderSide(const Chrome& ch, bool right, uint16_t* buf) {
  const SideScene s = makeSide(ch, right);
  if (s.kind == Side::Empty) {
    for (int i = 0; i < SIDE_W * SIDE_H; i++) buf[i] = TFT_CELLAR;
  } else {
    // Everything drawn is inside y < 92: two samples a pixel in each
    // direction, like the Keeper, for smooth edges.
    for (int y = 0; y < SIDE_H; y++) {
      for (int x = 0; x < SIDE_W; x++) {
        Rgb acc{0, 0, 0};
        for (int sy = 0; sy < 2; sy++) {
          for (int sx = 0; sx < 2; sx++) {
            const Rgb c = sideSample(s, ch, x + 0.25f + 0.5f * sx, y + 0.25f + 0.5f * sy);
            acc.r += c.r, acc.g += c.g, acc.b += c.b;
          }
        }
        buf[y * SIDE_W + x] = pack({acc.r / 4, acc.g / 4, acc.b / 4});
      }
    }
  }
  if (ch.fx > 0 && ch.fx < FX_FRAMES) confetti(ch, right, buf);
}

void renderTimeBar(const Chrome& ch, uint16_t* row) {
  if (ch.timePct == 0) {
    for (int x = 0; x < TIMEBAR_W; x++) row[x] = TFT_RIND;
    return;
  }
  // Red for the last fifth: hurry up (or let it run out to say no).
  const uint16_t on = ch.timePct <= 20 ? TFT_WAX : inkFor(ch.mood);
  const int n = TIMEBAR_W * ch.timePct / 100;
  for (int x = 0; x < TIMEBAR_W; x++) row[x] = x < n ? on : TFT_RIND_EDGE;
}

Zone zoneAt(int x, int y) {
  if (x < 0 || y < 0 || x >= TFT_W || y >= TFT_H) return Zone::None;
  if (y < SIDE_H) {
    if (x < SIDE_W) return Zone::Left;
    if (x >= SIDE_RIGHT_X) return Zone::Right;
    return Zone::Keeper;
  }
  return panelPixel(x, y, nullptr) ? Zone::Panel : Zone::None;
}

int checkChoiceAt(int x, int y) {
  if (zoneAt(x, y) != Zone::Panel) return -1;
  const int row = (y - FRAME_Y) / FRAME_SCALE;  // row of the 128x64 screen
  if (row < 12) return -1;
  // A line is 14 rows tall; the row between two lines is not part of either.
  const int i = (row - 12) / 15, inLine = (row - 12) % 15;
  if (i >= static_cast<int>(CHECK_CHOICES) || inLine > 13) return -1;
  return i;
}

int swipeOf(int x0, int y0, int x1, int y1) {
  const int dx = x1 - x0, dy = y1 - y0;
  if (abs(dx) < SWIPE_MIN_PX || abs(dy) * 2 > abs(dx)) return 0;
  return dx < 0 ? -1 : 1;
}

void composeTft(const Canvas& c, const Chrome& ch, float lookX, float lookY, float blink, int lift, uint16_t* out) {
  for (int y = 0; y < TFT_H; y++) {
    for (int x = 0; x < TFT_W; x++) {
      bool edge = false;
      out[y * TFT_W + x] = panelPixel(x, y, &edge) ? (edge ? TFT_RIND_EDGE : TFT_RIND) : TFT_CELLAR;
    }
  }
  static uint16_t keeper[KEEPER_W * KEEPER_SPRITE_ROWS];
  renderKeeper(keeper, KEEPER_SPRITE_ROWS, ch.mood, lookX, lookY, blink);
  if (lift > KEEPER_LIFT_MAX) lift = KEEPER_LIFT_MAX;
  const int top = KEEPER_Y - lift;
  for (int y = top < 0 ? 0 : top; y < PANEL_Y; y++) {
    const int row = y - top;
    if (row < 0 || row >= KEEPER_SPRITE_ROWS) continue;
    memcpy(out + y * TFT_W + KEEPER_X, keeper + row * KEEPER_W, KEEPER_W * sizeof(uint16_t));
  }
  static uint16_t side[SIDE_W * SIDE_H];
  for (int r = 0; r < 2; r++) {
    renderSide(ch, r == 1, side);
    const int x0 = r == 1 ? SIDE_RIGHT_X : 0;
    for (int y = 0; y < SIDE_H; y++) memcpy(out + y * TFT_W + x0, side + y * SIDE_W, SIDE_W * sizeof(uint16_t));
  }
  const InkSet ink = inkSetFor(ch.mood);
  uint16_t row[SCREEN_W * FRAME_SCALE];
  for (int y = 0; y < SCREEN_H; y++) {
    frameRow(c, y, ink, row);
    for (int k = 0; k < FRAME_SCALE; k++) {
      memcpy(out + (FRAME_Y + y * FRAME_SCALE + k) * TFT_W + FRAME_X, row, sizeof(row));
    }
  }
  uint16_t bar[TIMEBAR_W];
  renderTimeBar(ch, bar);
  for (int k = 0; k < TIMEBAR_H; k++) memcpy(out + (TIMEBAR_Y + k) * TFT_W + TIMEBAR_X, bar, sizeof(bar));
}

// ---------------------------------------------------------------- touch --

bool solveTouchCal(const int raw[TOUCH_CAL_POINTS][2], TouchCal& out) {
  out = TouchCal();
  const double x0 = raw[0][0], y0 = raw[0][1], x1 = raw[1][0], y1 = raw[1][1], x2 = raw[2][0], y2 = raw[2][1];
  const double sx0 = TOUCH_CAL_XY[0][0], sy0 = TOUCH_CAL_XY[0][1];
  const double sx1 = TOUCH_CAL_XY[1][0], sy1 = TOUCH_CAL_XY[1][1];
  const double sx2 = TOUCH_CAL_XY[2][0], sy2 = TOUCH_CAL_XY[2][1];
  // Twice the area of the raw triangle: near zero means the taps were in one
  // spot or on a line.
  const double det = x0 * (y1 - y2) + x1 * (y2 - y0) + x2 * (y0 - y1);
  if (det > -2.0e5 && det < 2.0e5) return false;
  out.a = static_cast<float>((sx0 * (y1 - y2) + sx1 * (y2 - y0) + sx2 * (y0 - y1)) / det);
  out.b = static_cast<float>((x0 * (sx1 - sx2) + x1 * (sx2 - sx0) + x2 * (sx0 - sx1)) / det);
  out.c = static_cast<float>(
      (x0 * (y1 * sx2 - y2 * sx1) + x1 * (y2 * sx0 - y0 * sx2) + x2 * (y0 * sx1 - y1 * sx0)) / det);
  out.d = static_cast<float>((sy0 * (y1 - y2) + sy1 * (y2 - y0) + sy2 * (y0 - y1)) / det);
  out.e = static_cast<float>((x0 * (sy1 - sy2) + x1 * (sy2 - sy0) + x2 * (sy0 - sy1)) / det);
  out.f = static_cast<float>(
      (x0 * (y1 * sy2 - y2 * sy1) + x1 * (y2 * sy0 - y0 * sy2) + x2 * (y0 * sy1 - y1 * sy0)) / det);
  // A real panel maps its 12-bit range onto the screen: roughly 0.03 to 0.3
  // pixels per raw step. Anything else was a mis-tap.
  const float scale = sqrtf(fabsf(out.a * out.e - out.b * out.d));
  if (!(scale > 0.02f && scale < 0.5f)) return false;
  out.valid = true;
  return true;
}

void mapTouch(const TouchCal& cal, int rx, int ry, int& x, int& y) {
  x = static_cast<int>(lroundf(cal.a * rx + cal.b * ry + cal.c));
  y = static_cast<int>(lroundf(cal.d * rx + cal.e * ry + cal.f));
}

TouchEvent TouchFilter::feed(bool pressed, int x, int y) {
  TouchEvent ev;
  if (pressed) {
    off_ = 0;
    if (!down_) {
      // The second sample must land near the first, or it is noise.
      if (on_ == 0 || fabsf(x - x_) > 40 || fabsf(y - y_) > 40) {
        on_ = 1;
        x_ = static_cast<float>(x), y_ = static_cast<float>(y);
        return ev;
      }
      x_ = (x_ + x) / 2, y_ = (y_ + y) / 2;
      on_ = 2;
      down_ = true;
      ev.type = TouchEvent::Down;
    } else {
      x_ += (x - x_) * 0.5f, y_ += (y - y_) * 0.5f;
      ev.type = TouchEvent::Move;
    }
    ev.x = static_cast<int>(x_), ev.y = static_cast<int>(y_);
    return ev;
  }
  on_ = 0;
  if (down_ && ++off_ >= 3) {
    down_ = false;
    off_ = 0;
    ev.type = TouchEvent::Up;
    ev.x = static_cast<int>(x_), ev.y = static_cast<int>(y_);
  }
  return ev;
}

}  // namespace ck
