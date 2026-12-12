"""Turns the screen frames written by ck_sim (PBM files) into one PNG sheet.

    ck_sim --render-samples out
    python screens_to_png.py out sheet.png [columns]

Standard library only. Pixels are drawn like a small blue-on-black OLED, so
the sheet shows what the device's screen will look like.
"""
import os
import struct
import sys
import zlib

SCALE = 3  # screen pixel -> 3x3 image pixels (2x2 lit + gap)
PAD = 14
LABEL_H = 0
ON = (120, 200, 255)
OFF = (8, 12, 20)
BG = (40, 40, 46)


def read_pbm(path):
    with open(path, "rb") as f:
        data = f.read()
    parts = data.split(b"\n", 2)
    if parts[0] != b"P4":
        raise ValueError(path + ": not a binary PBM")
    w, h = (int(v) for v in parts[1].split())
    raw = parts[2]
    stride = (w + 7) // 8
    return w, h, [[(raw[y * stride + x // 8] >> (7 - x % 8)) & 1 for x in range(w)] for y in range(h)]


def write_png(path, width, height, rows):
    def chunk(kind, payload):
        c = struct.pack(">I", len(payload)) + kind + payload
        return c + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)

    raw = b"".join(b"\x00" + bytes(r) for r in rows)
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    src, out = sys.argv[1], sys.argv[2]
    cols = int(sys.argv[3]) if len(sys.argv) > 3 else 4
    files = sorted(f for f in os.listdir(src) if f.endswith(".pbm"))
    if not files:
        print("no .pbm files in " + src)
        return 1
    frames = [read_pbm(os.path.join(src, f)) for f in files]
    w, h = frames[0][0], frames[0][1]
    cell_w, cell_h = w * SCALE, h * SCALE
    rows_n = (len(frames) + cols - 1) // cols
    W = cols * cell_w + (cols + 1) * PAD
    H = rows_n * cell_h + (rows_n + 1) * PAD
    img = [[BG for _ in range(W)] for _ in range(H)]
    for i, (_, _, px) in enumerate(frames):
        ox = PAD + (i % cols) * (cell_w + PAD)
        oy = PAD + (i // cols) * (cell_h + PAD)
        for y in range(h):
            for x in range(w):
                color = ON if px[y][x] else OFF
                for dy in range(SCALE):
                    for dx in range(SCALE):
                        lit = dx < SCALE - 1 and dy < SCALE - 1
                        img[oy + y * SCALE + dy][ox + x * SCALE + dx] = color if lit else OFF
    flat = [[c for p in row for c in p] for row in img]
    write_png(out, W, H, flat)
    print("wrote %s (%d screens)" % (out, len(frames)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
