#!/usr/bin/env python3
"""Generate the API 24/25 fallback launcher bitmaps (mipmap-*dpi/ic_launcher.png).

API 26+ uses the adaptive vector icon in mipmap-anydpi-v26; these PNGs are the
pre-adaptive fallback (minSdk is 24). Pure stdlib so CI-less regeneration works
anywhere. Usage: python3 make_launcher_fallbacks.py <res-dir>
"""
import struct
import sys
import zlib
from pathlib import Path

BG = (16, 24, 32, 255)          # #101820
TRI = (79, 209, 197, 255)       # #4FD1C5
DOT = (230, 250, 248, 255)      # #E6FAF8
# Triangle vertices + vertex-dot radius on a 192x192 canvas.
VERTS = [(96.0, 36.0), (160.0, 150.0), (32.0, 150.0)]
DOT_R = 8.0


def sign(ax, ay, bx, by, px, py):
    return (bx - ax) * (py - ay) - (by - ay) * (px - ax)


def in_triangle(px, py):
    d1 = sign(*VERTS[0], *VERTS[1], px, py)
    d2 = sign(*VERTS[1], *VERTS[2], px, py)
    d3 = sign(*VERTS[2], *VERTS[0], px, py)
    neg = (d1 < 0) or (d2 < 0) or (d3 < 0)
    pos = (d1 > 0) or (d2 > 0) or (d3 > 0)
    return not (neg and pos)


def render(size):
    s = size / 192.0
    rows = []
    for y in range(size):
        row = bytearray([0])  # PNG filter type 0
        for x in range(size):
            px, py = x / s, y / s
            c = BG
            for vx, vy in VERTS:
                if (px - vx) ** 2 + (py - vy) ** 2 <= DOT_R ** 2:
                    c = DOT
                    break
            else:
                if in_triangle(px, py):
                    c = TRI
            row += bytes(c)
        rows.append(bytes(row))
    return b"".join(rows)


def chunk(tag, data):
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def write_png(path, size):
    raw = render(size)
    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)
    print(f"wrote {path} ({size}x{size}, {len(png)} bytes)")


if __name__ == "__main__":
    res = Path(sys.argv[1] if len(sys.argv) > 1 else "android/app/src/main/res")
    for dpi, px in [("mdpi", 48), ("hdpi", 72), ("xhdpi", 96), ("xxhdpi", 144), ("xxxhdpi", 192)]:
        write_png(res / f"mipmap-{dpi}" / "ic_launcher.png", px)
