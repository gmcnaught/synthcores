#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""megcat.py STIM OUT_FILTERED BOOT_SAMPLES -> prints JSON-ish counts of MEG writes by kind,
split boot/after, and writes STIM without any MEG write (program, map, const, offset, LFO, reverb RAM)."""
import sys
import collections
PRG = {0x40f, 0x44e, 0x44f, 0x48e, 0x48f}
MAP = {0x60e, 0x64e, 0x68e, 0x6ce, 0x70e, 0x74e, 0x78e, 0x7ce}
REV = {0x80e, 0x80f, 0x94e, 0x94f, 0x98e, 0x98f}
def kind(reg):
    s = reg & 0x3f
    if reg in PRG: return "prg"
    if reg in MAP: return "map"
    if reg in REV: return "revram"
    if reg == 0x40e: return "lfo"
    if s in (0x21, 0x23, 0x25, 0x27, 0x29, 0x2b): return "const"
    if s in (0x30, 0x31): return "offset"
    if s in (0x3e, 0x3f): return "lfo"
    return None
stim, outp, boot = sys.argv[1], sys.argv[2], int(sys.argv[3])
c = collections.Counter(); vals = collections.defaultdict(set); reads = collections.Counter()
with open(stim) as f, open(outp, "w") as o:
    for line in f:
        p = line.split()
        if len(p) >= 3 and p[1] in ("w", "r"):
            reg = int(p[2], 16); k = kind(reg)
            if k:
                ph = "boot" if int(p[0]) < boot else "play"
                if p[1] == "w":
                    c[k + "." + ph] += 1; vals[k].add(p[3])
                    continue
                reads[k + "." + ph] += 1
        o.write(line)
print(" ".join("%s=%d" % kv for kv in sorted(c.items())) or "none",
      "| distinct values:", " ".join("%s=%d" % (k, len(v)) for k, v in sorted(vals.items())),
      "| MEG reads:", " ".join("%s=%d" % kv for kv in sorted(reads.items())) or "none")
