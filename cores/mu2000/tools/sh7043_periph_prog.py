#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Random SH-2 programs that drive the SH7043's on-chip peripherals, for the Y2 peripheral HDL
check (MU2000_COSIM_PERIPH=1 under the co-simulation; tests/y2_check.sh).

Usage:
  sh7043_periph_prog.py SEED OUT.bin [--ops N]    write a program image; prints its stop PC

The image is a program ROM as the CPU sees it (vectors at 0, code at 001000, BRA $ at the end).
Every vector but reset points to a handler at 000C00 that saves R0, clears CMF in both CMT
channels (keeping CKS and CMIE) and returns with RTE. The program writes and reads at random:
- the CMT's registers (CMSTR, CMCSR0/1, CMCNT0/1, CMCOR0/1; words and bytes): small compare values
  so matches are frequent, every clock select, CMIE on and off, starts and stops, counter and
  compare writes while running, CMF clears;
- the INTC's IPRA-H, ICR and ISR (words and bytes): random levels, IRQ edge/level selects;
- the MTU's channels 0, 1 and 3 and TSTR (bytes for the 8-bit registers, words for TCNT/TGR and
  for pairs of 8-bit registers): internal clocks only (TPSC), every CCLR and CKEG, TIER, TSR
  writes, small TGRs, TCNT writes and reads, starts and stops;
- SR's interrupt mask (LDC), so interrupts are taken at random levels (the reference's USB
  keep-alive raises IRQ2 in test-ROM mode too);
with delay loops of random length between them.
"""
import argparse
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from sh2_randprog import ENTRY, Asm  # noqa: E402

CMT = 0xFFFF83D0
REGS = {"CMSTR": 0, "CMCSR0": 2, "CMCNT0": 4, "CMCOR0": 6, "CMCSR1": 8, "CMCNT1": 10, "CMCOR1": 12}
INTC = 0xFFFF8348
INTC_REGS = {"IPRA": 0, "IPRB": 2, "IPRC": 4, "IPRD": 6, "IPRE": 8, "IPRF": 10, "IPRG": 12, "IPRH": 14,
             "ICR": 16, "ISR": 18}
HANDLER = 0x0C00
# MTU: base registers R4 (8200), R5 (8220), R6 (8240), R7 (8260, ch0), R8 (8280, ch1)
MTU_BASES = {4: 0xFFFF8200, 5: 0xFFFF8220, 6: 0xFFFF8240, 7: 0xFFFF8260, 8: 0xFFFF8280}
# channel -> (TCR, TIER, TSR, TCNT, [TGR...], allowed TPSC, TGR count) as absolute addresses
MTU_CH = {
    0: (0xFFFF8260, 0xFFFF8264, 0xFFFF8265, 0xFFFF8266, [0xFFFF8268, 0xFFFF826A, 0xFFFF826C, 0xFFFF826E], [0, 1, 2, 3], 4),
    1: (0xFFFF8280, 0xFFFF8284, 0xFFFF8285, 0xFFFF8286, [0xFFFF8288, 0xFFFF828A], [0, 1, 2, 3, 6], 2),
    3: (0xFFFF8200, 0xFFFF8208, 0xFFFF822C, 0xFFFF8210, [0xFFFF8218, 0xFFFF821A, 0xFFFF8224, 0xFFFF8226], [0, 1, 2, 3, 4, 5], 4),
}


def base_for(addr, size):
    """(register, displacement) for MOV.B/MOV.W @(disp,Rn): the nearest base below addr in reach."""
    for rn, b in sorted(MTU_BASES.items(), key=lambda kv: -kv[1]):
        d = addr - b
        if 0 <= d <= (15 if size == 1 else 30) and d % size == 0:
            return rn, d
    raise ValueError(hex(addr))


def mtu_access(a, rnd, addr, size, write, value=0):
    rn, d = base_for(addr, size)
    if write:
        if value < 0x80:
            a.w(0xE000 | value)
        else:
            a.load32(0, value)
        a.w((0x8000 if size == 1 else 0x8100) | rn << 4 | d // size)
    else:
        a.w((0x8400 if size == 1 else 0x8500) | rn << 4 | d // size)


def handler():
    """000C00: push R0, R13; clear CMF in CMCSR0/1 keeping CKS and CMIE; pop; RTE."""
    h = [0x2F06, 0x2FD6]                  # MOV.L R0,@-R15; MOV.L R13,@-R15
    h += [0xDD01, 0xA003, 0x0009, 0x0009, CMT >> 16, CMT & 0xFFFF]   # MOV.L @(1,PC),R13 (literal at C0C); BRA over it
    for off in (2, 8):
        h += [0x85D0 | off >> 1]          # MOV.W @(off,R13),R0
        h += [0xC947]                     # AND #0x47,R0
        h += [0x81D0 | off >> 1]          # MOV.W R0,@(off,R13)
    h += [0x6DF6, 0x60F6, 0x002B, 0x0009]  # MOV.L @R15+,R13; MOV.L @R15+,R0; RTE; NOP
    return h


def program(seed, ops):
    rnd = random.Random(seed)
    a = Asm()
    a.load32(1, CMT)                      # R1: the CMT's registers
    a.load32(3, INTC)                     # R3: the INTC's registers
    for rn, b in MTU_BASES.items():
        a.load32(rn, b)
    for _ in range(ops):
        kind = rnd.random()
        if kind < 0.35:                   # MTU
            k2 = rnd.random()
            if k2 < 0.08:
                mtu_access(a, rnd, 0xFFFF8240, 1, True, rnd.choice([0, 1, 2, 0x40, 0x43, 0x43, 0x03, 0x41]))
                continue
            ch = rnd.choice([0, 1, 3])
            tcr, tier, tsr, tcnt, tgrs, tpsc, ntgr = MTU_CH[ch]
            if k2 < 0.18:
                cclr = rnd.randrange(4) << 5
                if ntgr == 4 and rnd.random() < 0.3:
                    cclr |= 0x80
                mtu_access(a, rnd, tcr, 1, True, cclr | rnd.randrange(4) << 3 | rnd.choice(tpsc))
            elif k2 < 0.28:
                mtu_access(a, rnd, tier, 1, True, rnd.randrange(0x20) & (0x13 if ntgr == 2 else 0x1F))
            elif k2 < 0.36:
                mtu_access(a, rnd, tsr, 1, True, rnd.randrange(0x100))
            elif k2 < 0.52:
                mtu_access(a, rnd, rnd.choice(tgrs), 2, True, rnd.choice([rnd.randrange(1, 40), rnd.randrange(1, 400), 0xFFFF]))
            elif k2 < 0.58:
                mtu_access(a, rnd, tcnt, 2, True, rnd.choice([0, rnd.randrange(300), rnd.randrange(0x10000)]))
            elif k2 < 0.7:
                mtu_access(a, rnd, tcnt, 2, False)
            elif k2 < 0.8:
                mtu_access(a, rnd, tsr, 1, False)
            elif k2 < 0.88 and ch != 3:
                mtu_access(a, rnd, tier & ~1, 2, False)     # TIER/TSR pair as a word (ch 0, 1)
            else:
                mtu_access(a, rnd, rnd.choice(tgrs), 2, False)
            continue
        kind = rnd.random()
        if kind < 0.3:                    # INTC register
            reg = rnd.choice(list(INTC_REGS))
            off = INTC_REGS[reg]
            if rnd.random() < 0.6:
                v = rnd.randrange(0x10000) if reg != "ICR" else rnd.randrange(0x100)
                if rnd.random() < 0.2:
                    half = rnd.randrange(2)
                    a.w(0xE000 | ((v >> 8) & 0xFF if half == 0 else v & 0xFF))
                    a.w(0x8000 | 3 << 4 | (off + half))           # MOV.B R0,@(off+half,R3)
                else:
                    a.load32(0, v)
                    a.w(0x8100 | 3 << 4 | (off >> 1))             # MOV.W R0,@(off,R3)
            else:
                a.w(0x8500 | 3 << 4 | (off >> 1))                 # MOV.W @(off,R3),R0
            continue
        if kind < 0.37:                   # SR interrupt mask
            a.load32(2, rnd.choice([0, 0, rnd.randrange(16)]) << 4)
            a.w(0x420E)                                           # LDC R2,SR
            continue
        reg = rnd.choice(list(REGS))
        off = REGS[reg]
        if kind < 0.6:                    # CMT write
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
        elif kind < 0.9:                  # CMT read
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
    a.load32(2, 0xF0)
    a.w(0x420E)                                                   # LDC R2,SR: masked again at the end
    a.label("stop")
    stop = a.pc
    a.branch(0xA000, "stop", 12)                                  # BRA $
    a.w(0x0009)                                                   # NOP (delay slot)
    a.finish()
    img = bytearray(ENTRY + 2 * len(a.h))
    img[0:4] = ENTRY.to_bytes(4, "big")
    img[4:8] = (0x0043FFF0).to_bytes(4, "big")
    for v in range(2, 256):
        img[4 * v:4 * v + 4] = HANDLER.to_bytes(4, "big")
    for i, h in enumerate(handler()):
        img[HANDLER + 2 * i:HANDLER + 2 * i + 2] = h.to_bytes(2, "big")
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
