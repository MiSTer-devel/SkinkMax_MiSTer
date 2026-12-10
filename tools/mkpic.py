#!/usr/bin/env python3
# The boot loader's picture: tools/mkpic.py IN.png OUT.PIC
#
# SKINKMAX.PIC, on the card's FAT32 partition by SKINKMAX.BIN, is what the
# boot loader (sw/boot/main.c) shows over its progress bar: 16 bytes of
# header, "SKMXPIC1", the width and the height (16 bits each, little
# endian) and 4 zero bytes; then the pixels, row by row from the top, in
# the screen's RGB565, little endian. Transparent parts of IN go onto
# black, the screen's colour. At most 640 x 360, to leave room for the
# loader's text and its bar.
import struct
import sys

from PIL import Image

MAX_W, MAX_H = 640, 360


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: mkpic.py IN.png OUT.PIC")
    im = Image.open(sys.argv[1]).convert("RGBA")
    w, h = im.size
    if w > MAX_W or h > MAX_H:
        sys.exit(f"{sys.argv[1]} is {w} x {h}; at most {MAX_W} x {MAX_H}")
    black = Image.new("RGBA", im.size, (0, 0, 0, 255))
    rgb = Image.alpha_composite(black, im).convert("RGB")
    out = bytearray(b"SKMXPIC1" + struct.pack("<HHI", w, h, 0))
    for r, g, b in rgb.getdata():
        out += struct.pack("<H", (r >> 3) << 11 | (g >> 2) << 5 | b >> 3)
    with open(sys.argv[2], "wb") as f:
        f.write(out)


if __name__ == "__main__":
    main()
