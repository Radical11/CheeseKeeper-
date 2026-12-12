// Driver for the resistive touch panel on the red ILI9341 TFT modules: an
// XPT2046 (or ADS7843 / TSC2046) controller on its own five pins (T_CLK,
// T_CS, T_DIN, T_DO, T_IRQ), bit-banged so it never shares a bus with the
// display. ESP32 / Arduino only; the portable part (calibration, filtering,
// what a touch means) is in ck_tftui.
//
// Reading sequence as in the reference drivers: pressure (Z1, Z2) first, then
// a throw-away X, then three X/Y pairs, the best two of three averaged, and a
// last command that powers the converter down with the pen interrupt on.
#pragma once

#include <Arduino.h>

namespace ck {

class Touch {
 public:
  struct Pins {
    int clk, cs, din, dout, irq;  // irq may be -1
  };

  // Pressure (z) below this is "not touched".
  static constexpr int Z_THRESHOLD = 350;

  // True if a controller answers. Without one (nothing wired), T_DO reads
  // high through its pull-up and every reply is 8191: more than a 12-bit
  // converter can say. A line stuck low reads 0, and a real panel's Z2
  // never does (about 4095 untouched, mid-range pressed), so both are told
  // apart from a real controller, touched or not.
  bool begin(const Pins& p) {
    pins_ = p;
    pinMode(p.clk, OUTPUT);
    digitalWrite(p.clk, LOW);
    pinMode(p.din, OUTPUT);
    digitalWrite(p.din, LOW);
    pinMode(p.cs, OUTPUT);
    digitalWrite(p.cs, HIGH);
    pinMode(p.dout, INPUT_PULLUP);
    if (p.irq >= 0) pinMode(p.irq, INPUT_PULLUP);
    delay(2);
    int good = 0;
    for (int i = 0; i < 4; i++) {
      digitalWrite(p.cs, LOW);
      transfer8(0xB1);                         // Z1
      const int z1 = transfer16(0xC1) >> 3;    // Z2 next
      const int z2 = transfer16(0xD0) >> 3;    // then power down, pen interrupt on
      transfer16(0);
      digitalWrite(p.cs, HIGH);
      if (z1 <= 4095 && z2 >= 200 && z2 <= 4095) good++;
      probeZ1_ = z1, probeZ2_ = z2;
      delay(1);
    }
    present_ = good >= 3;
    return present_;
  }

  bool present() const { return present_; }

  // What the last probe in begin() read, for the serial console: 8191 is no
  // reply at all (T_DO pulled up), 0 a T_DO line held low.
  int probeZ1() const { return probeZ1_; }
  int probeZ2() const { return probeZ2_; }

  // One reading. Returns true if the panel is pressed, with the raw 12-bit
  // position and the pressure.
  bool read(int& rx, int& ry, int& z) {
    if (!present_) return false;
    // Once the pen-interrupt line has been seen working, a high line means
    // "not touched" and saves the SPI traffic. (It may not be wired.)
    if (pins_.irq >= 0 && irqWorks_ && digitalRead(pins_.irq) == HIGH) return false;
    int d[6] = {0};
    digitalWrite(pins_.cs, LOW);
    transfer8(0xB1);  // Z1
    const int z1 = transfer16(0xC1) >> 3;  // Z2 next
    const int z2 = transfer16(0x91) >> 3;  // X next
    z = z1 + 4095 - z2;
    const bool pressed = z >= Z_THRESHOLD && z1 < 4096 && z2 < 4096;
    if (pressed) {
      transfer16(0x91);  // the first X after the pressure readings is noisy
      d[0] = transfer16(0xD1) >> 3;
      d[1] = transfer16(0x91) >> 3;
      d[2] = transfer16(0xD1) >> 3;
      d[3] = transfer16(0x91) >> 3;
    }
    d[4] = transfer16(0xD0) >> 3;  // last Y, then power down (pen interrupt on)
    d[5] = transfer16(0) >> 3;
    digitalWrite(pins_.cs, HIGH);
    if (!pressed) return false;
    if (pins_.irq >= 0 && digitalRead(pins_.irq) == LOW) irqWorks_ = true;
    rx = bestTwo(d[0], d[2], d[4]);
    ry = bestTwo(d[1], d[3], d[5]);
    return true;
  }

 private:
  // Of three readings, the average of the two closest together.
  static int bestTwo(int a, int b, int c) {
    const int ab = abs(a - b), ac = abs(a - c), bc = abs(b - c);
    if (ab <= ac && ab <= bc) return (a + b) / 2;
    if (ac <= ab && ac <= bc) return (a + c) / 2;
    return (b + c) / 2;
  }

  // SPI mode 0 by hand, about 400 kHz: data out before the rising edge,
  // data in after it.
  uint32_t shift(uint32_t out, int bits) {
    uint32_t in = 0;
    for (int i = bits - 1; i >= 0; i--) {
      digitalWrite(pins_.din, (out >> i) & 1);
      delayMicroseconds(1);
      digitalWrite(pins_.clk, HIGH);
      delayMicroseconds(1);
      in = (in << 1) | (digitalRead(pins_.dout) ? 1u : 0u);
      digitalWrite(pins_.clk, LOW);
    }
    return in;
  }
  void transfer8(uint8_t out) { shift(out, 8); }
  int transfer16(uint16_t out) { return static_cast<int>(shift(out, 16)); }

  Pins pins_{-1, -1, -1, -1, -1};
  bool present_ = false;
  bool irqWorks_ = false;
  int probeZ1_ = -1, probeZ2_ = -1;
};

}  // namespace ck
