#!/usr/bin/env python3
"""Turn a PVRTC level written by IOS32_TEXDUMP into a picture.

There is no reading a compressed texture back -- not out of GL, not out of
Metal -- so the only way to look at one is to keep the bytes as they arrived
and decode them somewhere else.  gles_bridge's glCompressedTexImage2D writes
them to `tex<name>.<w>x<h>.<format>.bin`; this reads that name and writes a PPM
beside it.

One pixel per 4x4 block, and deliberately: what is decoded is the pair of
endpoint colours each block carries, averaged.  The modulation bits and the
bilinear interpolation between neighbouring blocks are what make PVRTC's fine
detail, and they are not what a texture is asked about here -- "is this white
or is it grey" is a question the endpoints answer on their own, at a quarter
the width, without a decoder anyone has to trust.

Usage: tools/pvrtc.py tex27.512x512.8c00.bin [out.ppm]
"""
import re
import struct
import sys


def morton(i):
    """The (x, y) of the i'th block. PVRTC stores blocks in Z order."""
    x = y = 0
    for bit in range(16):
        x |= ((i >> (2 * bit)) & 1) << bit
        y |= ((i >> (2 * bit + 1)) & 1) << bit
    return x, y


def five(v):
    return (v << 3) | (v >> 2)


def four(v):
    return (v << 4) | v


def three(v):
    return (v << 5) | (v << 2) | (v >> 1)


def endpoints(colour):
    """Colour A and colour B out of a block's high word.

    A is bits 1..14 and B is bits 16..31, each with its own opacity flag: an
    opaque endpoint spends its bits on colour alone and a transparent one gives
    three of them to alpha.
    """
    a_bits = (colour >> 1) & 0x3FFF
    if (colour >> 15) & 1:
        a = (five((a_bits >> 9) & 31), five((a_bits >> 4) & 31), four(a_bits & 15))
    else:
        a = (four((a_bits >> 7) & 15), four((a_bits >> 3) & 15), three(a_bits & 7))
    b_bits = (colour >> 16) & 0x7FFF
    if (colour >> 31) & 1:
        b = (five((b_bits >> 10) & 31), five((b_bits >> 5) & 31), five(b_bits & 31))
    else:
        b = (four((b_bits >> 8) & 15), four((b_bits >> 4) & 15), four(b_bits & 15))
    return a, b


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    path = argv[1]
    m = re.search(r"\.(\d+)x(\d+)\.([0-9a-fA-F]{4})\.bin$", path)
    if not m:
        sys.exit("the name has to carry the size and format: "
                 "tex<n>.<w>x<h>.<format>.bin")
    w, h, fmt = int(m.group(1)), int(m.group(2)), int(m.group(3), 16)
    # 0x8c00/0x8c02 are the 4bpp formats; 0x8c01/0x8c03 the 2bpp ones, whose
    # blocks cover 8x4 pixels instead of 4x4.
    bw, bh = (4, 4) if fmt in (0x8C00, 0x8C02) else (8, 4)
    data = open(path, "rb").read()
    cols, rows = max(w // bw, 1), max(h // bh, 1)
    out = [[(0, 0, 0)] * cols for _ in range(rows)]
    for i in range(min(len(data) // 8, cols * rows)):
        bx, by = morton(i)
        if bx >= cols or by >= rows:
            continue
        _, colour = struct.unpack_from("<II", data, i * 8)
        a, b = endpoints(colour)
        out[by][bx] = tuple((a[c] + b[c]) // 2 for c in range(3))
    dest = argv[2] if len(argv) > 2 else path.rsplit(".bin", 1)[0] + ".ppm"
    with open(dest, "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (cols, rows))
        for row in out:
            for px in row:
                f.write(bytes(px))
    bright = sum(sum(p) for row in out for p in row) / (3 * cols * rows)
    print("%s: %dx%d blocks, mean brightness %.1f of 255" % (dest, cols, rows, bright))


if __name__ == "__main__":
    main(sys.argv)
