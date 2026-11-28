#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Random SH-2 programs that drive the SH7043's on-chip peripherals, for the Y2 peripheral HDL
check (MU2000_COSIM_PERIPH=1 under the co-simulation; tests/y2_check.sh).

Usage:
  sh7043_periph_prog.py SEED OUT.bin [--ops N]    write a program image; prints its stop PC

The image is a program ROM as the CPU sees it (vectors at 0, code at 001000, BRA $ at the end).
Interrupts stay masked (SR.I = 15 after reset), so a raised CMI is counted by the check but never
taken. The program writes and reads the CMT's registers at random (CMSTR, CMCSR0/1, CMCNT0/1,
CMCOR0/1; words and bytes): small compare values so matches are frequent, every clock select,
CMIE on and off, starts and stops, counter and compare writes while running, CMF clears, and
delay loops of random length between them.
"""
import argparse
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from sh2_randprog import ENTRY, Asm  # noqa: E402

CMT = 0xFFFF83D0
REGS = {"CMSTR": 0, "CMCSR0": 2, "CMCNT0": 4, "CMCOR0": 6, "CMCSR1": 8, "CMCNT1": 10, "CMCOR1": 12}


def program(seed, ops):
    rnd = random.Random(seed)
    a = Asm()
    a.load32(1, CMT)                      # R1: the CMT's registers
    for _ in range(ops):
        kind = rnd.random()
        reg = rnd.choice(list(REGS))
        off = REGS[reg]
        if kind < 0.45:                   # write
            if reg == "CMSTR":
                v = rnd.choice([0, 1, 2, 3, 3, 3])
            elif reg.startswith("CMCSR"):
                v = rnd.randrange(4) | (0x40 if rnd.random() < 0.5 else 0)   # CKS, CMIE; CMF written 0
            elif reg.startswith("CMCOR"):
                v = rnd.choice([rnd.randrange(1, 8), rnd.randrange(1, 200), rnd.randrange(0x10000)])
            else:
                v = rnd.choice([0, rnd.randrange(16), rnd.randrange(0x10000)])
            if rnd.random() < 0.15:       # a byte write to one half
                half = rnd.randrange(2)
                b = (v >> 8) & 0xFF if half == 0 else v & 0xFF
                a.w(0xE000 | b)                                   # MOV #b,R0 (sign extension irrelevant)
                a.w(0x8000 | 1 << 4 | (off + half))               # MOV.B R0,@(off+half,R1)
            else:
                if v < 0x80:
                    a.w(0xE000 | v)                               # MOV #v,R0
                else:
                    a.load32(0, v)
                a.w(0x8100 | 1 << 4 | (off >> 1))                 # MOV.W R0,@(off,R1)
        elif kind < 0.9:                  # read
            if rnd.random() < 0.15:
                a.w(0x8400 | 1 << 4 | (off + rnd.randrange(2)))   # MOV.B @(off+h,R1),R0
            else:
                a.w(0x8500 | 1 << 4 | (off >> 1))                 # MOV.W @(off,R1),R0
        else:                             # delay loop: MOV #n,R2; DT R2; BF back
            n = rnd.choice([1, 3, 10, 40, 120])
            a.w(0xE200 | n)
            lab = "d%d" % len(a.h)
            a.label(lab)
            a.w(0x4210)                                           # DT R2
            a.branch(0x8B00, lab, 8)                              # BF lab
    a.label("stop")
    stop = a.pc
    a.branch(0xA000, "stop", 12)                                  # BRA $
    a.w(0x0009)                                                   # NOP (delay slot)
    a.finish()
    img = bytearray(ENTRY + 2 * len(a.h))
    img[0:4] = ENTRY.to_bytes(4, "big")
    img[4:8] = (0x0043FFF0).to_bytes(4, "big")
    for i, h in enumerate(a.h):
        img[ENTRY + 2 * i:ENTRY + 2 * i + 2] = h.to_bytes(2, "big")
    return bytes(img), stop


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("seed", type=int)
    ap.add_argument("out")
    ap.add_argument("--ops", type=int, default=300)
    a = ap.parse_args()
    img, stop = program(a.seed, a.ops)
    Path(a.out).write_bytes(img)
    print("%06x" % stop)


if __name__ == "__main__":
    main()
