#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""extra_midi.py REF_TOOLS_DIR OUTDIR: writes the slave-MEG cases (sx_*.mid) and prints "name path seconds".
Cases that put insertion/variation effects on parts whose
voices spill onto the slave SWP30 (96 held voices), on port A and port B."""
import sys
sys.path.insert(0, sys.argv[1])
import make_test_midi as m
out = sys.argv[2] if __name__ == "__main__" else None
PROGS = (0, 11, 19, 24, 30, 33, 40, 48, 56, 0, 65, 71, 73, 81, 89, 98)
INS_TYPES = ((0x4c, 0x00), (0x48, 0x00), (0x5e, 0x00), (0x49, 0x00))   # distortion, phaser, lo-fi, overdrive-ish

def chords(ch, t0, n=6, vel=96, dur=3.0, base=40):
    ev = []
    for j in range(n):
        ev += m.note(ch, base + ch + 3 * j, vel, t0 + ch * 0.01 + j * 0.003, dur)
    return ev

def ins_blocks(parts, t):
    ev = []
    for b, (part, ty) in enumerate(zip(parts, INS_TYPES)):
        ev += [(t + b * 0.02, m.xg([0x03, b, 0x00, ty[0], ty[1]])),
               (t + b * 0.02 + 0.01, m.xg([0x03, b, 0x0c, part]))]
    return ev

def var_ins(part, t):
    return [(t, m.xg([0x02, 0x01, 0x40, 0x4c, 0x00])), (t + 0.01, m.xg([0x02, 0x01, 0x5a, 0x00])),
            (t + 0.02, m.xg([0x02, 0x01, 0x5b, part]))]

def progs(ev, t=1.0):
    for ch in range(16):
        if ch != 9:
            ev.append((t, bytes([0xc0 | ch, PROGS[ch]])))

def sx_ins_a():
    ev = m.head(); progs(ev)
    ev += ins_blocks((15, 14, 13, 12), 1.05) + var_ins(11, 1.15)
    for ch in range(16):
        ev += chords(ch, 1.4)
    return [m.track(m.seq(ev))], 5.5

def sx_ins_b():
    a = m.head(); progs(a)
    a += ins_blocks((16, 17, 18, 19), 1.05) + var_ins(20, 1.15)
    for ch in range(16):
        a += chords(ch, 1.4, n=4)
    b = []
    progs(b)
    for ch in range(8):
        b += chords(ch, 1.45, n=4, base=52)
    return [m.track(m.seq(a), port=0), m.track(m.seq(b), port=1)], 5.5

def sx_sysfx():
    ev = m.head(); progs(ev)
    ev += [(1.05, m.xg([0x02, 0x01, 0x00, 0x04, 0x00])),   # reverb type
           (1.06, m.xg([0x02, 0x01, 0x20, 0x42, 0x00])),   # chorus type
           (1.07, m.xg([0x02, 0x01, 0x40, 0x05, 0x00])),   # variation type (delay)
           (1.08, m.xg([0x02, 0x01, 0x5a, 0x01]))]         # variation: system
    for ch in range(16):
        ev += [(1.1, bytes([0xb0 | ch, 91, 127])), (1.1, bytes([0xb0 | ch, 93, 127])),
               (1.1, bytes([0xb0 | ch, 94, 127]))]
        ev += chords(ch, 1.4)
    return [m.track(m.seq(ev))], 5.5

if __name__ == "__main__":
    def blocks_case(blocks, parts):
        ev = m.head(); progs(ev)
        for i, (b, p) in enumerate(zip(blocks, parts)):
            ev += [(1.05 + i * 0.02, m.xg([0x03, b, 0x00, 0x4c, 0x00])), (1.06 + i * 0.02, m.xg([0x03, b, 0x0c, p]))]
        for ch in range(16):
            ev += chords(ch, 1.4)
        return [m.track(m.seq(ev))], 5.5
    cases = (("sx_ins_a", sx_ins_a), ("sx_ins_b", sx_ins_b), ("sx_sysfx", sx_sysfx),
             ("sx_ins12", lambda: blocks_case((0, 1), (15, 14))), ("sx_ins34", lambda: blocks_case((2, 3), (15, 14))),
             ("sx_ins12_low", lambda: blocks_case((0, 1), (0, 1))))
    for name, fn in cases:
        tracks, secs = fn()
        m.write("%s/%s.mid" % (out, name), tracks)
        print(name, "%s/%s.mid" % (out, name), secs)
