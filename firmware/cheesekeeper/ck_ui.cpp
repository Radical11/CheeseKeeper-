#include "ck_ui.h"

#include <stdio.h>
#include <string.h>

#include "ck_font.h"

namespace ck {

// ------------------------------------------------------------------ canvas --

namespace {

const uint8_t* glyph(char ch) {
  unsigned c = static_cast<uint8_t>(ch);
  if (c < 0x20 || c > 0x80) c = '?';
  return FONT5X7[c - 0x20];
}

}  // namespace

void Canvas::clear() {
  memset(px, 0, sizeof(px));
  memset(text, 0, sizeof(text));
  lines = 0;
  lastY_ = -1000;
}

bool Canvas::operator==(const Canvas& o) const { return memcmp(px, o.px, sizeof(px)) == 0; }

void Canvas::setPixel(int x, int y, bool on) {
  if (x < 0 || x >= SCREEN_W || y < 0 || y >= SCREEN_H) return;
  uint8_t bit = static_cast<uint8_t>(1u << (y & 7));
  if (on) {
    px[y >> 3][x] |= bit;
  } else {
    px[y >> 3][x] &= static_cast<uint8_t>(~bit);
  }
}

void Canvas::fillRect(int x, int y, int w, int h, bool on) {
  for (int yy = y; yy < y + h; yy++) {
    for (int xx = x; xx < x + w; xx++) setPixel(xx, yy, on);
  }
}

// Text on the same baseline as the previous call joins its line.
void Canvas::note(int y, const char* s) {
  if (lines == 0 || y != lastY_) {
    if (lines >= CANVAS_LINES) return;
    lines++;
  }
  lastY_ = y;
  char* t = text[lines - 1];
  size_t n = strlen(t);
  const size_t cap = sizeof(text[0]) - 1;
  if (n > 0 && n < cap) t[n++] = ' ';
  for (; *s && n < cap; s++) {
    if (*s == GLYPH_ELLIPSIS) {
      for (int i = 0; i < 3 && n < cap; i++) t[n++] = '.';
    } else {
      t[n++] = (*s == GLYPH_ARROW) ? '>' : *s;
    }
  }
  t[n] = 0;
}

void Canvas::print(int x, int y, const char* s, bool invert) {
  note(y, s);
  for (; *s && x < SCREEN_W; s++, x += 6) {
    const uint8_t* g = glyph(*s);
    for (int col = 0; col < 5; col++) {
      for (int row = 0; row < 8; row++) {
        if ((g[col] >> row) & 1) setPixel(x + col, y + row, !invert);
      }
    }
  }
}

void Canvas::printBig(int x, int y, const char* s) {
  note(y, s);
  for (; *s && x < SCREEN_W; s++, x += 12) {
    const uint8_t* g = glyph(*s);
    for (int col = 0; col < 5; col++) {
      for (int row = 0; row < 8; row++) {
        if ((g[col] >> row) & 1) fillRect(x + 2 * col, y + 2 * row, 2, 2);
      }
    }
  }
}

// ---------------------------------------------------------------- helpers --

bool roundUpDecimal(char* s, size_t maxLen) {
  size_t len = strlen(s);
  if (len <= maxLen) return true;
  const char* dot = strchr(s, '.');
  if (dot == nullptr) return false;
  size_t intLen = static_cast<size_t>(dot - s);
  if (intLen > maxLen) return false;
  size_t keep = maxLen >= intLen + 2 ? maxLen - intLen - 1 : 0;  // fraction digits kept
  size_t cut = keep == 0 ? intLen : intLen + 1 + keep;
  bool droppedNonZero = false;
  for (size_t i = cut; i < len; i++) {
    if (s[i] >= '1' && s[i] <= '9') droppedNonZero = true;
  }
  s[cut] = 0;
  if (droppedNonZero) {  // add one unit in the last kept place, with carry
    int i = static_cast<int>(strlen(s)) - 1;
    for (; i >= 0; i--) {
      if (s[i] == '.') continue;
      if (s[i] == '9') {
        s[i] = '0';
        continue;
      }
      s[i]++;
      break;
    }
    if (i < 0) {  // 9.99 -> 10.00
      memmove(s + 1, s, strlen(s) + 1);
      s[0] = '1';
    }
  }
  if (strchr(s, '.')) {
    size_t n = strlen(s);
    while (n > 0 && s[n - 1] == '0') s[--n] = 0;
    if (n > 0 && s[n - 1] == '.') s[--n] = 0;
  }
  return strlen(s) <= maxLen;
}

namespace {

// Vertical layout (pixels).
constexpr int BAR_H = 9;       // lit title bar
constexpr int TOP = 12;        // first content line
constexpr int LINE = 8;        // 1x line pitch
constexpr int RULE_Y = 53;     // dotted line above the button hint
constexpr int FOOT_Y = 56;     // button hint

int textWidth(const char* s) { return static_cast<int>(strlen(s)) * 6 - 1; }

void center(Canvas& c, int y, const char* s) {
  int x = (SCREEN_W - textWidth(s)) / 2;
  c.print(x < 0 ? 0 : x, y, s);
}

void centerBig(Canvas& c, int y, const char* s) {
  int x = (SCREEN_W - (static_cast<int>(strlen(s)) * 12 - 2)) / 2;
  c.printBig(x < 0 ? 0 : x, y, s);
}

// Copies s into a line of at most `cols` characters, ending in an ellipsis
// if it had to be cut.
void fit(const char* s, size_t cols, char* out) {
  size_t len = strlen(s);
  if (len <= cols) {
    memcpy(out, s, len + 1);
    return;
  }
  memcpy(out, s, cols - 1);
  out[cols - 1] = GLYPH_ELLIPSIS;
  out[cols] = 0;
}

// Lit title bar: text on the left, a short value (countdown) on the right.
void header(Canvas& c, const char* left, const char* right) {
  c.fillRect(0, 0, SCREEN_W, BAR_H);
  size_t cols = SCREEN_COLS;
  if (right && *right) cols -= strlen(right) + 1;
  char buf[SCREEN_COLS + 1];
  fit(left, cols, buf);
  c.print(2, 1, buf, true);
  if (right && *right) c.print(SCREEN_W - textWidth(right) - 2, 1, right, true);
}

// The button hint at the bottom of a prompt.
void footer(Canvas& c, const char* left, const char* right) {
  for (int x = 0; x < SCREEN_W; x += 2) c.setPixel(x, RULE_Y, true);
  c.print(0, FOOT_Y, left);
  if (right && *right) c.print(SCREEN_W - textWidth(right), FOOT_Y, right);
}

// Word-wraps text from line y down (21 characters a line, at most maxLines);
// '\n' forces a new line.
void paragraph(Canvas& c, int y, int maxLines, const char* text) {
  const char* p = text;
  for (int n = 0; *p && n < maxLines; n++) {
    while (*p == ' ') p++;
    const char* nl = strchr(p, '\n');
    size_t len = nl ? static_cast<size_t>(nl - p) : strlen(p);
    size_t take = len;
    if (take > static_cast<size_t>(SCREEN_COLS)) {
      take = SCREEN_COLS;
      while (take > 0 && p[take] != ' ') take--;
      if (take == 0) take = SCREEN_COLS;  // one long word: hard break
    }
    char line[SCREEN_COLS + 1];
    memcpy(line, p, take);
    line[take] = 0;
    c.print(0, y, line);
    y += LINE;
    p += take;
    if (*p == '\n') p++;
  }
}

void countdown(uint32_t ms, char* out) {
  snprintf(out, 8, "%us", static_cast<unsigned>((ms + 999) / 1000));
}

const char* chainShort(uint64_t id, char* buf) {
  switch (id) {
    case 1: return "MAINNET";
    case 11155111: return "SEPOLIA";
    case 17000: return "HOLESKY";
    case 1337:
    case 31337: return "LOCAL CHAIN";
    default: {
      char n[24];
      u64ToDecimal(id, n);
      snprintf(buf, 32, "CHAIN %s", n);
      return buf;
    }
  }
}

// "0x5a Aeb6 053F ..." in groups of four, four groups a line: easy to check
// group by group against the address the payee gave you.
void addressGroups(Canvas& c, int x0, int y, const char* addr) {
  size_t len = strlen(addr);
  int group = 0;
  for (size_t i = 0; i < len; i += 4, group++) {
    char g[5];
    size_t n = len - i < 4 ? len - i : 4;
    memcpy(g, addr + i, n);
    g[n] = 0;
    c.print(x0 + (group % 4) * 28, y + (group / 4) * LINE, g);
  }
}

// An unknown token's raw amount: exact when it fits, else "~1.2345e24".
void compactInteger(const char* dec, char* out, size_t outLen) {
  size_t len = strlen(dec);
  if (len <= 15) {
    snprintf(out, outLen, "%s", dec);
    return;
  }
  snprintf(out, outLen, "~%c.%.4se%u", dec[0], dec + 1, static_cast<unsigned>(len - 1));
}

// ------------------------------------------------------------------ screens --

void signScreen(const Status& st, Canvas& c) {
  const TxSummary& tx = *st.tx;
  char chainBuf[32], left[48], right[8];
  countdown(st.promptMsLeft, right);
  snprintf(left, sizeof(left), "SIGN? %s", chainShort(tx.chainId, chainBuf));
  header(c, left, right);

  const bool knownChain = knownChainName(tx.chainId) != nullptr;
  const char* coin = knownChain ? "ETH" : "coin";
  const int page = static_cast<int>((st.promptElapsedMs / PAGE_MS) % 2);

  if (page == 0) {
    // What leaves the wallet, then where it goes.
    char amount[82], line[100];
    const char* symbol = coin;
    bool unknownToken = false;
    if (!tx.token) {
      formatUnits(tx.amount, 18, amount);
    } else {
      unsigned decimals = 0;
      symbol = knownTokenSymbol(tx.chainId, tx.to, &decimals);
      if (symbol) {
        formatUnits(tx.amount, decimals, amount);
      } else {
        char raw[82];
        u256ToDecimal(tx.amount, raw);
        compactInteger(raw, amount, sizeof(amount));
        symbol = "units";
        unknownToken = true;
      }
    }
    snprintf(line, sizeof(line), "%s %s", amount, symbol);
    char buf[SCREEN_COLS + 1];
    if (unknownToken) {
      c.print(0, TOP - 1, "UNKNOWN TOKEN:");
      fit(line, SCREEN_COLS, buf);
      c.print(0, TOP - 1 + LINE, buf);
    } else if (strlen(line) <= 10) {
      centerBig(c, TOP - 1, line);
    } else if (strlen(line) <= static_cast<size_t>(SCREEN_COLS)) {
      center(c, TOP + 3, line);
    } else {
      fit(amount, SCREEN_COLS, buf);
      c.print(0, TOP - 1, buf);
      c.print(0, TOP - 1 + LINE, symbol);
    }
    char rcpt[43];
    checksumAddress(tx.recipient, rcpt);
    const int y = 29;
    c.print(0, y, "to");
    addressGroups(c, 17, y, rcpt);
  } else {
    // The rest of what gets signed.
    char fee[96], line[SCREEN_COLS + 32], n[24];
    formatUnits(tx.maxFee, 18, fee);
    size_t room = SCREEN_COLS - strlen("max fee ") - 1 - strlen(coin);
    if (roundUpDecimal(fee, room)) {
      snprintf(line, sizeof(line), "max fee %s %s", fee, coin);
    } else {
      snprintf(line, sizeof(line), "max fee: see console");
    }
    c.print(0, TOP, line);
    u64ToDecimal(tx.nonce, n);
    snprintf(line, sizeof(line), "nonce %s", n);
    c.print(0, TOP + LINE, line);
    const int y = TOP + 2 * LINE + 4;
    if (tx.token) {
      unsigned decimals = 0;
      const char* symbol = knownTokenSymbol(tx.chainId, tx.to, &decimals);
      char label[SCREEN_COLS + 8], contract[43];
      if (symbol) {
        snprintf(label, sizeof(label), "%s token contract:", symbol);
      } else {
        snprintf(label, sizeof(label), "UNKNOWN token at:");
      }
      c.print(0, y, label);
      checksumAddress(tx.to, contract);
      char a[22], b[22];
      memcpy(a, contract, 21);
      a[21] = 0;
      memcpy(b, contract + 21, 22);
      c.print(0, y + LINE, a);
      c.print(0, y + 2 * LINE, b);
    } else {
      c.print(0, y, "Plain transfer: no");
      c.print(0, y + LINE, "contract is called.");
    }
  }
  footer(c, "BOOT = sign", page == 0 ? "1/2" : "2/2");
}

void pairScreen(const Status& st, const UiExtras& ex, Canvas& c) {
  char right[8];
  countdown(st.promptMsLeft, right);
  header(c, "PAIR WITH PHONE?", right);
  paragraph(c, TOP, 3, "Set up a wallet on this device? The app must show this ID:");
  center(c, TOP + 3 * LINE + 3, ex.fingerprint ? ex.fingerprint : "?");
  footer(c, "BOOT = pair", "wait=no");
}

void eraseScreen(const Status& st, Canvas& c) {
  char right[8];
  countdown(st.promptMsLeft, right);
  header(c, "ERASE WALLET?", right);
  paragraph(c, TOP, 5,
            "Deletes the wallet key from this device. Only your recovery phrase can bring "
            "the funds back.");
  footer(c, "BOOT = erase", "wait=no");
}

struct NoticeText {
  const char* code;
  const char* big;
  const char* body;
};

const NoticeText NOTICES[] = {
    {"signed", "SIGNED", "The signature went to your phone."},
    {"paired", "PAIRED", "The wallet is set up. Only your phone can talk to this device."},
    {"erased", "ERASED", "The wallet key is gone from this device."},
    {"wiped", "ERASED", "Too many wrong passwords: the wallet key is gone."},
    {"button_timeout", "TIMED OUT", "No button press. Nothing was signed or changed."},
    {"cancelled", "CANCELLED", "The phone withdrew the request. Nothing was signed."},
    {"unsupported_tx", "REFUSED", "Only plain ETH and token transfers are signed."},
    {"bad_tx", "REFUSED", "The transaction was malformed."},
    {"bad_proof", "DENIED", nullptr},  // body depends on the counter
    {"storage_error", "ERROR", "Storage failed."},
    {"crypto_error", "ERROR", "Signing failed."},
};

// Big word in the middle, explanation below.
void message(Canvas& c, const char* title, const char* big, const char* body) {
  header(c, title, "");
  centerBig(c, TOP + 2, big);
  paragraph(c, TOP + 21, 3, body);
}

bool noticeScreen(const Status& st, Canvas& c) {
  if (st.notice == nullptr || st.noticeAgeMs >= NOTICE_MS) return false;
  const NoticeText* n = nullptr;
  for (const NoticeText& t : NOTICES) {
    if (strcmp(t.code, st.notice) == 0) n = &t;
  }
  if (n == nullptr) return false;
  if (n->body) {
    message(c, "CheeseKeeper", n->big, n->body);
  } else {
    char body[96];
    uint32_t left = st.maxFailures > st.failures ? st.maxFailures - st.failures : 0;
    snprintf(body, sizeof(body), "Wrong password.\n%u more and the key is erased.",
             static_cast<unsigned>(left));
    message(c, "CheeseKeeper", n->big, body);
  }
  return true;
}

void lockoutScreen(const Status& st, Canvas& c) {
  char body[96];
  uint32_t s = (st.lockedMs + 999) / 1000;
  snprintf(body, sizeof(body), "Try again in %u:%02u\n%u wrong passwords.\nErased at %u.",
           static_cast<unsigned>(s / 60), static_cast<unsigned>(s % 60),
           static_cast<unsigned>(st.failures), static_cast<unsigned>(st.maxFailures));
  message(c, "CheeseKeeper", "LOCKED", body);
}

void idleScreen(const Status& st, const UiExtras& ex, Canvas& c) {
  header(c, "CheeseKeeper", "v" CK_FW_VERSION);
  centerBig(c, TOP, st.provisioned ? "READY" : "NOT SET UP");
  const char* link = st.session       ? "Phone connected."
                     : st.connected   ? "Phone connecting..."
                     : st.provisioned ? "Waiting for phone."
                                      : "Set it up in the app.";
  center(c, TOP + 18, link);
  if (ex.fingerprint) {
    c.print(0, 45, "ID");
    c.print(SCREEN_W - textWidth(ex.fingerprint), 45, ex.fingerprint);
  }
  if (ex.name) c.print(0, 55, ex.name);
}

}  // namespace

bool screenIsIdle(const Status& st, const UiExtras& ex) {
  return !st.faulted && ex.resetHoldMsLeft == 0 && st.prompt == Prompt::None &&
         !(st.notice != nullptr && st.noticeAgeMs < NOTICE_MS) && st.lockedMs == 0;
}

void renderScreen(const Status& st, const UiExtras& ex, Canvas& c) {
  c.clear();
  if (st.faulted) {
    message(c, "CheeseKeeper", "FAULT", "Self-test failed. Do not use this device.");
    return;
  }
  if (ex.resetHoldMsLeft > 0) {
    char big[16];
    snprintf(big, sizeof(big), "ERASE %us",
             static_cast<unsigned>((ex.resetHoldMsLeft + 999) / 1000));
    message(c, "FACTORY RESET", big, "Keep holding BOOT to erase this device. Let go to cancel.");
    return;
  }
  switch (st.prompt) {
    case Prompt::Sign:
      if (st.tx) return signScreen(st, c);
      break;
    case Prompt::Pair:
      return pairScreen(st, ex, c);
    case Prompt::Erase:
      return eraseScreen(st, c);
    case Prompt::None:
      break;
  }
  if (noticeScreen(st, c)) return;
  if (st.lockedMs > 0) return lockoutScreen(st, c);
  idleScreen(st, ex, c);
}

}  // namespace ck
