"""Turns the colour-screen frames written by ck_sim (tft/*.ppm) into one PNG
sheet, so the TFT layout can be checked without hardware.

    ck_sim --render-samples out
    python tft_to_png.py out/tft sheet.png [columns] [name-filter ...]

Standard library only.
"""
import os
import struct
import sys
import zlib

PAD = 12
BG = (24, 20, 16)


def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    parts = data.split(b"\n", 3)
    if parts[0] != b"P6":
        raise ValueError(path + ": not a binary PPM")
    w, h = (int(v) for v in parts[1].split())
    return w, h, parts[3]


def write_png(path, w, h, rows):
    raw = b"".join(b"\x00" + bytes(r) for r in rows)

    def chunk(kind, body):
        c = struct.pack(">I", len(body)) + kind + body
        return c + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)))
        f.write(chunk(b"IDAT", zlib.compress(raw, 9)))
        f.write(chunk(b"IEND", b""))


def main():
    src, out = sys.argv[1], sys.argv[2]
    cols = int(sys.argv[3]) if len(sys.argv) > 3 else 4
    names = sorted(n for n in os.listdir(src) if n.endswith(".ppm"))
    if len(sys.argv) > 4:
        wanted = sys.argv[4:]
        names = [n for n in names if any(k in n for k in wanted)]
    frames = [read_ppm(os.path.join(src, n)) for n in names]
    fw, fh = frames[0][0], frames[0][1]
    rows_n = (len(frames) + cols - 1) // cols
    W = cols * fw + (cols + 1) * PAD
    H = rows_n * fh + (rows_n + 1) * PAD
    img = [bytearray(bytes(BG) * W) for _ in range(H)]
    for i, (w, h, px) in enumerate(frames):
        ox = PAD + (i % cols) * (fw + PAD)
        oy = PAD + (i // cols) * (fh + PAD)
        for y in range(h):
            img[oy + y][ox * 3:(ox + w) * 3] = px[y * w * 3:(y + 1) * w * 3]
    write_png(out, W, H, img)
    print("wrote", out, len(frames), "frames")


if __name__ == "__main__":
    main()
