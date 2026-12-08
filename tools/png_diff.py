#!/usr/bin/env python3
"""How far apart two PNG images are, or every pair of same-named images in
two directories, with nothing beyond the standard library (no PIL on the
machines this runs on).

    python3 tools/png_diff.py before.png after.png
    python3 tools/png_diff.py BEFORE_DIR AFTER_DIR

For two directories -- two runs of `tools/compositor_checks.sh`, one from each
of two builds -- every `.png` under the first is compared with the file at the
same path under the second. The committed images under `docs/` are a poor
baseline: fonts, the driver and where a real pointer rests change them from
machine to machine, so compare two builds on one machine instead.

Prints, for each pair, how many pixels differ and the largest difference in
any colour channel; alpha is not compared. Exits 1 when any pair differs or
has different sizes, and 2 when a file is missing or is not an 8-bit PNG
this reads (greyscale, RGB or RGBA, not interlaced).
"""

import os
import struct
import sys
import zlib


def load(path):
    """Returns (width, height, bytes per pixel, pixels) of an 8-bit PNG."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    at = 8
    idat = b""
    width = height = colour = None
    while at < len(data):
        length, kind = struct.unpack(">I4s", data[at : at + 8])
        body = data[at + 8 : at + 8 + length]
        at += 12 + length
        if kind == b"IHDR":
            width, height, depth, colour, _, _, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or interlace != 0 or colour not in (0, 2, 6):
                raise ValueError(f"depth {depth}, colour type {colour}, interlace {interlace}")
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
    if width is None:
        raise ValueError("no IHDR")
    bpp = {0: 1, 2: 3, 6: 4}[colour]
    raw = zlib.decompress(idat)
    stride = width * bpp
    pixels = bytearray()
    prev = bytearray(stride)
    o = 0
    for _ in range(height):
        kind = raw[o]
        line = bytearray(raw[o + 1 : o + 1 + stride])
        o += 1 + stride
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b = prev[x]
            c = prev[x - bpp] if x >= bpp else 0
            if kind == 1:
                line[x] = (line[x] + a) & 255
            elif kind == 2:
                line[x] = (line[x] + b) & 255
            elif kind == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        pixels += line
        prev = line
    return width, height, bpp, pixels


def colour_at(pixels, bpp, i):
    """The colour of pixel i as (r, g, b)."""
    k = i * bpp
    if bpp == 1:
        return (pixels[k],) * 3
    return tuple(pixels[k : k + 3])


def compare(a_path, b_path):
    """Prints how far apart the two are; returns 0 if the same, 1 if not."""
    aw, ah, abpp, a = load(a_path)
    bw, bh, bbpp, b = load(b_path)
    if (aw, ah) != (bw, bh):
        print(f"{b_path}: {aw}x{ah} against {bw}x{bh}")
        return 1
    differ = 0
    worst = 0
    for i in range(aw * ah):
        ca = colour_at(a, abpp, i)
        cb = colour_at(b, bbpp, i)
        if ca != cb:
            differ += 1
            worst = max(worst, max(abs(x - y) for x, y in zip(ca, cb)))
    share = 100 * differ / (aw * ah)
    print(f"{b_path}: {aw}x{ah}, {differ} pixels differ ({share:.2f}%), largest channel difference {worst}")
    return 1 if differ else 0


def pngs_under(root):
    for here, _, files in os.walk(root):
        for name in sorted(files):
            if name.endswith(".png"):
                yield os.path.relpath(os.path.join(here, name), root)


def main(argv):
    if len(argv) != 3:
        print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
        return 2
    first, second = argv[1], argv[2]
    try:
        if not os.path.isdir(first):
            return compare(first, second)
        result = 0
        found = False
        for rel in sorted(pngs_under(first)):
            found = True
            other = os.path.join(second, rel)
            if not os.path.exists(other):
                print(f"{other}: missing")
                result = 2
                continue
            result = max(result, compare(os.path.join(first, rel), other))
        if not found:
            print(f"{first}: no PNG files", file=sys.stderr)
            return 2
        return result
    except (OSError, ValueError, zlib.error) as e:
        print(f"png_diff: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
