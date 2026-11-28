#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Check the SWP00 compressed-sample (format 3, DPCM) decoder against a real-chip capture.

Usage: dpcm_capture_check.py CAPTURE [FORMAT]

CAPTURE is the text file Olivier Galibert published in the discussion of MAME commit b75872cb
(https://og.kervella.org/piano-58.txt, not committed here): one line a byte of the piano sample
for note 58 with columns  index(hex)  byte  SWP00-output  SWP20-output. The SWP00 column was
played with format 0x12 (mode 2, scale 4), the default FORMAT.

Decodes the bytes two ways and counts the samples equal to the SWP00 column, at shifts -1..+1:
  mame  streaming_block::dpcm_step at MAME db140b2d (truncating decay, delta set to 0 on a clamp)
  chip  mame/patches/0004 (issue #94): line for line the patched dpcm_step, which hdl/swp00's
        dpcm_step copies; the U3 gate keeps the HDL equal to it
Exits 1 unless 'chip' matches every sample at some shift.
"""
import sys


def expand(i):
    if i == 0x80:
        return 0x88
    e = (i >> 5) & 3
    base = ((i & 0x1f) << e) + (0, 0x20, 0x60, 0xe0)[e]
    return -base if i & 0x80 else base


def max_value(scale):
    return 0x7fff - ((1 << scale) - 1)


def ctrunc(a, b):   # C integer division, truncating towards zero
    q = abs(a) // b
    return q if a >= 0 else -q


def mame(data, fmt):
    mode, scale = fmt & 3, (fmt >> 2) & 7
    s1 = delta = 0
    out = []
    for b in data:
        d = delta + expand(b)
        s = s1 + (d << scale)
        if s < -0x8000:
            s, d = -0x8000, 0
        elif s > max_value(scale):
            s, d = max_value(scale), 0
        s1 = s
        delta = (ctrunc(d * 7, 8), ctrunc(d * 3, 4), ctrunc(d, 2), 0)[mode]
        out.append(s1)
    return out


def chip(data, fmt):
    mode, scale = fmt & 3, (fmt >> 2) & 7
    s1 = dpcm_delta = 0     # dpcm_delta = delta * 256 + (-r)
    out = []
    for b in data:
        acc = s1 >> scale
        rem = -(dpcm_delta & 7)
        delta = (dpcm_delta >> 8) + expand(b)
        s1 = min(max((acc + delta) << scale, -0x8000), max_value(scale))
        delta = (s1 >> scale) - acc
        if mode == 3:
            dpcm_delta = 0
        else:
            k, sh = ((7, 3), (3, 2), (1, 1))[mode]
            y = k * delta + rem
            m = y & ((1 << sh) - 1)
            dpcm_delta = (y >> sh) * 256 + ((1 << sh) - m if m else 0)
        out.append(s1)
    return out


def main():
    with open(sys.argv[1]) as f:
        rows = [line.split() for line in f if line.strip()]
    fmt = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0x12
    data = [int(r[1]) for r in rows]
    cap = [int(r[2]) for r in rows]
    ok = False
    for name, f in (("mame", mame), ("chip", chip)):
        out = f(data, fmt)
        for sh in (-1, 0, 1):
            pairs = [(cap[i], out[i + sh]) for i in range(len(cap)) if 0 <= i + sh < len(out)]
            eq = sum(a == b for a, b in pairs)
            mean = sum(a - b for a, b in pairs) / len(pairs)
            print(f"{name} shift {sh:+d}: {eq}/{len(pairs)} samples equal, mean capture-decoder {mean:+.2f}")
            ok |= name == "chip" and eq == len(pairs)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
