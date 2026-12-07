// Colour-screen layout and the Keeper mascot. See ck_tftui.h.
//
// The Keeper is the same drawing as the app's KeeperPainter
// (lib/widgets/keeper.dart), rasterised here pixel by pixel with 2x2
// supersampling: no graphics library, so the PC simulator draws exactly what
// the device shows.
#include "ck_tftui.h"

#include <math.h>
#include <string.h>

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
  P top[3], front[4];
  struct Hole {
    float cx, cy, rx, ry;
  } holesTop[3], holesFront[3];
  struct Eye {
    float cx, cy, rx, ry;
    float px, py, pr;  // pupil
    float lidY;        // lid edge (only if 0 < lid)
    float lid;
    P curve[N + 1];    // closed / happy eye, or the lid edge
  } eye[2];
  P mouth[N + 1];
};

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
    eye.lid = m == Mood::Happy ? 0 : lid;
    const float cx = eye.cx, cy = eye.cy, rx = eye.rx, ry = eye.ry;
    if (m == Mood::Happy) {
      bezier({cx - rx * 0.85f, cy + ry * 0.25f}, {cx, cy - ry * 0.85f}, {cx + rx * 0.85f, cy + ry * 0.25f}, eye.curve);
    } else if (lid > 0.97f) {
      bezier({cx - rx * 0.85f, cy}, {cx, cy + ry * 0.6f}, {cx + rx * 0.85f, cy}, eye.curve);
    } else {
      eye.lidY = cy - ry + lid * 2 * ry;
      bezier({cx - rx, eye.lidY}, {cx, eye.lidY + ry * 0.12f}, {cx + rx, eye.lidY}, eye.curve);
    }
  }

  P mo = p(0.345f, 0.80f);
  switch (m) {
    case Mood::Happy:
      bezier({mo.x - w * 0.06f, mo.y - h * 0.012f}, {mo.x, mo.y + h * 0.1f}, {mo.x + w * 0.06f, mo.y - h * 0.012f},
             s.mouth);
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
  return s;
}

Rgb holeColor(const Scene::Hole& o, float x, float y, bool* in) {
  *in = inEllipse(o.cx, o.cy, o.rx, o.ry, x, y);
  if (!*in) return kCellar;
  // A darker crescent at the top left gives the hole its depth.
  return inEllipse(o.cx + o.rx * 0.32f, o.cy + o.ry * 0.4f, o.rx, o.ry, x, y) ? kCheddarDeep : kHoleShadow;
}

Rgb sample(const Scene& s, float x, float y) {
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
    if (s.mood == Mood::Happy || e.lid > 0.97f) {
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

  // Mouth and blush live in the lower middle of the face.
  if (y < 0.74f * h || x < 0.10f * w || x > 0.60f * w) return col;

  // Blush when pleased or bashful.
  if (s.mood == Mood::Happy || s.mood == Mood::Shy) {
    if (inEllipse(0.17f * w, 0.79f * h, 0.04f * w, 0.0225f * h, x, y) ||
        inEllipse(0.52f * w, 0.81f * h, 0.04f * w, 0.0225f * h, x, y))
      col = mix(col, kWax, 0.35f);
  }

  // Mouth.
  const float mx = 0.345f * w, my = 0.80f * h;
  switch (s.mood) {
    case Mood::Happy:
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

}  // namespace

Mood moodFor(const Status& st, const UiExtras& ex) {
  if (st.faulted || ex.resetHoldMsLeft > 0) return Mood::Alarmed;
  switch (st.prompt) {
    case Prompt::Sign:
      return st.payee == Payee::Lookalike ? Mood::Alarmed : Mood::Watching;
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
        {"signed", Mood::Happy},         {"paired", Mood::Happy},          {"policy_set", Mood::Happy},
        {"cooling_started", Mood::Sleepy}, {"cooling_off", Mood::Sleepy}, {"button_timeout", Mood::Sleepy},
        {"cancelled", Mood::Sleepy},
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

uint16_t inkFor(Mood m) {
  switch (m) {
    case Mood::Alarmed:
      return TFT_WAX;
    case Mood::Happy:
      return TFT_CHIVE;
    default:
      return TFT_CHEDDAR;
  }
}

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

void frameRow(const Canvas& c, int y, uint16_t on, uint16_t off, uint16_t* out) {
  for (int x = 0; x < SCREEN_W; x++) {
    uint16_t v = c.pixel(x, y) ? on : off;
    for (int k = 0; k < FRAME_SCALE; k++) out[x * FRAME_SCALE + k] = v;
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

void composeTft(const Canvas& c, Mood m, float lookX, float lookY, float blink, uint16_t* out) {
  for (int y = 0; y < TFT_H; y++) {
    for (int x = 0; x < TFT_W; x++) {
      bool edge = false;
      out[y * TFT_W + x] = panelPixel(x, y, &edge) ? (edge ? TFT_RIND_EDGE : TFT_RIND) : TFT_CELLAR;
    }
  }
  static uint16_t keeper[KEEPER_W * KEEPER_ROWS];
  renderKeeper(keeper, KEEPER_ROWS, m, lookX, lookY, blink);
  for (int y = 0; y < KEEPER_ROWS; y++) {
    memcpy(out + (KEEPER_Y + y) * TFT_W + KEEPER_X, keeper + y * KEEPER_W, KEEPER_W * sizeof(uint16_t));
  }
  uint16_t row[SCREEN_W * FRAME_SCALE];
  for (int y = 0; y < SCREEN_H; y++) {
    frameRow(c, y, inkFor(m), TFT_RIND, row);
    for (int k = 0; k < FRAME_SCALE; k++) {
      memcpy(out + (FRAME_Y + y * FRAME_SCALE + k) * TFT_W + FRAME_X, row, sizeof(row));
    }
  }
}

}  // namespace ck
