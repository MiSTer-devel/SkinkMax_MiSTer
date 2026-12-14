#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Checks the frames sim/run.sh wrote while running fbtest's simulation build
(skinkmax-os's fbtest/build-sim/boot1.rom).

    sim/check_frames.py SKINKMAX_OS [sim/frames]

SKINKMAX_OS is the software's repository, skinkmax-os, whose lib/ has the
font fbtest draws its text in. Each test card is drawn here from its
description (fbtest/main.c's opening comment), turned into the screen's
colours by the rules in rtl/skinkmax_video.sv's register notes, and placed
as the video registers place it (doubled, centred, in a frame of 480 lines
or the 70 Hz frame's 400), and every pixel of the frame is compared:

  * XRGB8888: the colour as it is
  * RGB565: each field widened to 8 bits by repeating its top bits
  * 8-bit indexed: the palette fbtest sets (the named colours at their own
    indices, the ramps in 48 steps from index 64)

Each card must turn up exactly once, in order, with no pixel wrong. Then the
page-flipping frames: each a bordered 320x240 screen, doubled, with one
32x32 square (64x64 on the screen).
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

GROUND, BORDER, TEXT, BAR = 0, 1, 2, 8
NAMED = {
    GROUND: 0x202020,
    BORDER: 0xFFFFFF,
    TEXT: 0xFFC000,
    BAR + 0: 0xFFFFFF,
    BAR + 1: 0xFFFF00,
    BAR + 2: 0x00FFFF,
    BAR + 3: 0x00FF00,
    BAR + 4: 0xFF00FF,
    BAR + 5: 0xFF0000,
    BAR + 6: 0x0000FF,
    BAR + 7: 0x000000,
}
RAMP_STEPS, RAMP_BASE = 48, 64
C8, RGB565, XRGB8888 = 0, 1, 2

# name, format, 320 wide, lines, each line shown once, 70 Hz
CARDS = [
    ("XRGB8888 640x480", XRGB8888, False, 480, False, False),
    ("RGB565 640x480", RGB565, False, 480, False, False),
    ("Indexed 640x480", C8, False, 480, False, False),
    ("Indexed 320x240", C8, True, 240, False, False),
    ("Indexed 320x200", C8, True, 200, False, False),
    ("Indexed 320x400 70 Hz", C8, True, 400, True, True),
    ("Indexed 640x400 70 Hz", C8, False, 400, False, True),
    ("RGB565 640x350 70 Hz", RGB565, False, 350, False, True),
    ("Indexed 320x200 70 Hz", C8, True, 200, False, True),
]


def font(skinkmax_os):
    src = (skinkmax_os / "lib/font8x8_basic.h").read_text()
    rows = re.findall(r"\{\s*((?:0x[0-9A-Fa-f]{2},?\s*){8})\}", src)
    assert len(rows) == 128, len(rows)
    return [[int(v, 16) for v in r.replace(",", " ").split()] for r in rows]


FONT = None


def palette():
    pal = dict(NAMED)
    for r in range(4):
        for i in range(RAMP_STEPS):
            v = i * 255 // (RAMP_STEPS - 1)
            pal[RAMP_BASE + r * RAMP_STEPS + i] = [v << 16, v << 8, v, v * 0x010101][r]
    return pal


PALETTE = palette()


def shown(fmt, index, rgb):
    """What the screen shows for a pixel drawn as (index, rgb)."""
    if fmt == C8:
        return PALETTE[index]
    if fmt == RGB565:
        r5, g6, b5 = rgb >> 19 & 31, rgb >> 10 & 63, rgb >> 3 & 31
        return ((r5 << 3 | r5 >> 2) << 16) | ((g6 << 2 | g6 >> 4) << 8) | (b5 << 3 | b5 >> 2)
    return rgb


def card(name, fmt, w, h):
    img = [[0] * w for _ in range(h)]

    def put(x, y, index, rgb):
        img[y][x] = shown(fmt, index, rgb)

    def rect(x0, y0, x1, y1, c):
        for y in range(y0, y1):
            for x in range(x0, x1):
                put(x, y, c, NAMED[c])

    rect(0, 0, w, h, GROUND)
    for k in range(8):
        rect(k * w // 8, h // 8, (k + 1) * w // 8, h // 2, BAR + k)
    for r in range(4):
        y0 = 9 * h // 16 + r * h // 12
        for x in range(w):
            level = x * 256 // w
            rgb = [level << 16, level << 8, level, level * 0x010101][r]
            index = RAMP_BASE + r * RAMP_STEPS + level * RAMP_STEPS // 256
            for y in range(y0, y0 + h // 16):
                put(x, y, index, rgb)
    for y in range(h - 40, h - 8):
        for x in range(w - 64, w - 8):
            c = BORDER if (x ^ y) & 1 else BAR + 7
            put(x, y, c, NAMED[c])
    scale = 2 if w >= 640 else 1
    x0 = 4
    for ch in name:
        for r in range(8 * scale):
            for c in range(8 * scale):
                if FONT[ord(ch) & 0x7F][r // scale] >> (c // scale) & 1:
                    put(x0 + c, 4 + r, TEXT, NAMED[TEXT])
        x0 += 8 * scale
    rect(0, 0, w, 1, BORDER)
    rect(0, h - 1, w, h, BORDER)
    rect(0, 0, 1, h, BORDER)
    rect(w - 1, 0, w, h, BORDER)
    return img


def on_screen(img, wide, tall, frame_lines):
    """The 640-wide frame showing img: each pixel twice across if wide, each
    line twice if tall, centred in frame_lines, black around."""
    sx, sy = (2 if wide else 1), (2 if tall else 1)
    frame = [[0] * 640 for _ in range(frame_lines)]
    top = (frame_lines - len(img) * sy) // 2
    for oy in range(len(img) * sy):
        row = img[oy // sy]
        frame[top + oy] = [row[ox // sx] for ox in range(640)]
    return frame


def read_ppm(path):
    data = path.read_bytes()
    head = data.split(b"\n", 3)
    assert head[0] == b"P6" and head[1] in (b"640 480", b"640 400") and head[2] == b"255", path
    h = int(head[1].split()[1])
    px = head[3]
    return [
        [px[3 * (y * 640 + x)] << 16 | px[3 * (y * 640 + x) + 1] << 8 | px[3 * (y * 640 + x) + 2] for x in range(640)]
        for y in range(h)
    ]


def wrong(a, b):
    if len(a) != len(b):
        return 640 * max(len(a), len(b))
    return sum(1 for ra, rb in zip(a, b) for pa, pb in zip(ra, rb) if pa != pb)


def main():
    global FONT
    if len(sys.argv) < 2:
        sys.exit(f"usage: {sys.argv[0]} SKINKMAX_OS [sim/frames]")
    FONT = font(pathlib.Path(sys.argv[1]))
    d = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / "sim/frames"
    frames = [(p.name, read_ppm(p)) for p in sorted(d.glob("frame_*.ppm"))]
    expected = [
        (name, on_screen(card(name, fmt, 320 if wide else 640, lines), wide, wide and not once, 400 if hz70 else 480))
        for name, fmt, wide, lines, once, hz70 in CARDS
    ]
    failed = 0
    at = 0
    for name, want in expected:
        found = None
        for i in range(at, len(frames)):
            if wrong(frames[i][1], want) == 0:
                found = i
                break
        if found is None:
            best = min(range(len(frames)), key=lambda i: wrong(frames[i][1], want))
            print(f"{name}: not found (closest {frames[best][0]}, {wrong(frames[best][1], want)} pixels wrong)")
            failed += 1
        else:
            print(f"{name}: {frames[found][0]}, every pixel right")
            at = found + 1

    # Page flipping: the frames after the last card
    flips = frames[at:]
    for fname, f in flips:
        sq = sum(1 for row in f for p in row if p in (NAMED[c] for c in range(BAR + 1, BAR + 7)) and p != 0xFFFFFF)
        border = len(f) == 480 and all(f[0][x] == 0xFFFFFF and f[479][x] == 0xFFFFFF for x in range(640)) and all(
            f[y][0] == 0xFFFFFF and f[y][639] == 0xFFFFFF for y in range(480)
        )
        ok = sq == 64 * 64 and border
        print(f"page flipping {fname}: square {sq} pixels, border {'whole' if border else 'broken'}")
        failed += not ok
    if not flips:
        print("page flipping: no frames")
        failed += 1
    print("PASS" if failed == 0 else f"FAIL ({failed})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
