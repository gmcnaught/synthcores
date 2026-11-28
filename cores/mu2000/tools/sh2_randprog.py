#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Random SH-2 test programs for the MU2000 Y0 reference and the Y1 comparison.

Usage:
  sh2_randprog.py gen SEED OUT.bin [--extra N] [--div1-distinct]
                                                    write a program image; prints its stop PC
  sh2_randprog.py coverage REF_DIR TRACE...         opcodes retired in y0trace traces, by the
                                                    reference's own decoder (REF_DIR/src/mame/cpu)

The image is the MU2000 program ROM as the CPU sees it (big-endian, from address 0). Every
SH-2 instruction form of the reference's decoder (sh.cpp execute_one and its tables, with
sh2.cpp's overrides) is emitted once in a shuffled order, then N more drawn at random. SLEEP is
left out: it waits for an interrupt, and test-ROM mode has none. Rules that keep a random
program on the rails:

  000000  vectors: reset PC 001000, SP 0043FFF0; every other entry -> the trap handler
  000C00  trap handler: RTE with a NOP in its delay slot (returns after the TRAPA)
  001000  R0-R14 random, GBR in RAM, then the instructions, then BRA $ (the stop PC)

- R15 is the stack: no instruction writes it except the RTE and TRAPA sequences.
- A memory operand's pointer register (R1-R14) is loaded just before it from a literal
  (MOV.L @(1,PC),Rn; BRA over the literal; NOP), so every data address is in work RAM
  404000-43DFFF and aligned to the access size. @(R0,Rn) and @(R0,GBR) load R0 with a small
  offset; @(disp,GBR) sets GBR first.
- A post-increment load and a pre-decrement store never use the same register for the data and
  the pointer; MAC.W and MAC.L use two different pointers.
- Branches go forward over 0-3 instructions that run only when a conditional branch is not
  taken. JMP, JSR, BRAF, BSRF, RTS and RTE get their target from a literal. TRAPA first sets
  VBR to 0. The delay slot of a delayed branch holds a register, immediate or memory
  instruction (never a branch, a PC-relative instruction, TRAPA, RTE or SLEEP).
"""
import argparse
import random
import re
import struct
from pathlib import Path

ENTRY, SP_INIT, TRAP = 0x1000, 0x43FFF0, 0xC00
RAM_LO, RAM_HI = 0x404000, 0x43D000
NOP = 0x0009


class Asm:
    """Halfwords from ENTRY, with literals that may name labels (resolved by finish())."""

    def __init__(self):
        self.h = []            # halfwords from ENTRY
        self.labels = {}
        self.fix = []          # (halfword index, kind, label, extra)
        self.loaded = set()    # registers loaded by load32 (delay-slot set-up tracking)

    @property
    def pc(self):
        return ENTRY + 2 * len(self.h)

    def w(self, v):
        self.h.append(v & 0xFFFF)

    def label(self, name):
        self.labels[name] = self.pc

    def load32(self, rn, value, kind="abs", extra=0):
        """MOV.L @(1,PC),Rn; BRA over the literal; NOP. value: int or label name."""
        a = self.pc
        self.loaded.add(rn)
        self.w(0xD001 | rn << 8)
        if a % 4 == 0:
            self.w(0xA003)
            self.w(NOP)
            self.w(NOP)                   # padding, never run
        else:
            self.w(0xA002)
            self.w(NOP)
        i = len(self.h)
        if isinstance(value, str):
            self.fix.append((i, kind, value, extra))
            value = 0
        self.w(value >> 16)
        self.w(value)

    def branch(self, op, label, bits):
        self.fix.append((len(self.h), "disp%d" % bits, label, op))
        self.w(op)

    def finish(self):
        for i, kind, label, extra in self.fix:
            t = self.labels[label]
            if kind == "abs":
                v = t
            elif kind == "rel":           # BRAF / BSRF: target - (address of the branch + 4)
                v = t - (extra + 4)
            else:                         # PC-relative branch displacement
                bits = int(kind[4:])
                d = (t - (ENTRY + 2 * i + 4)) // 2
                assert -(1 << (bits - 1)) <= d < (1 << (bits - 1)), (label, d)
                self.h[i] = extra | (d & ((1 << bits) - 1))
                continue
            v &= 0xFFFFFFFF
            self.h[i], self.h[i + 1] = v >> 16, v & 0xFFFF


# Forms: handler name (as in the reference's decoder) -> (encoding, operand kind).
# Kinds: n (Rn written), nm (Rn written from Rm), m (Rm read only), nn (Rn read only),
# z (no operand), i8n (imm, Rn), i8 (imm with R0), and the memory and branch kinds below.
F = {
    # register and immediate
    "MOV": (0x6003, "nm"), "NOT": (0x6007, "nm"), "SWAPB": (0x6008, "nm"), "SWAPW": (0x6009, "nm"),
    "NEGC": (0x600A, "nm"), "NEG": (0x600B, "nm"), "EXTUB": (0x600C, "nm"), "EXTUW": (0x600D, "nm"),
    "EXTSB": (0x600E, "nm"), "EXTSW": (0x600F, "nm"),
    "DIV0S": (0x2007, "nmr"), "TST": (0x2008, "nmr"), "AND": (0x2009, "nm"), "XOR": (0x200A, "nm"),
    "OR": (0x200B, "nm"), "CMPSTR": (0x200C, "nmr"), "XTRCT": (0x200D, "nm"), "MULU": (0x200E, "nmr"),
    "MULS": (0x200F, "nmr"), "MULL": (0x0007, "nmr"),
    "CMPEQ": (0x3000, "nmr"), "CMPHS": (0x3002, "nmr"), "CMPGE": (0x3003, "nmr"), "DIV1": (0x3004, "nm"),
    "DMULU": (0x3005, "nmr"), "CMPHI": (0x3006, "nmr"), "CMPGT": (0x3007, "nmr"), "SUB": (0x3008, "nm"),
    "SUBC": (0x300A, "nm"), "SUBV": (0x300B, "nm"), "ADD": (0x300C, "nm"), "DMULS": (0x300D, "nmr"),
    "ADDC": (0x300E, "nm"), "ADDV": (0x300F, "nm"),
    "SHLL": (0x4000, "n"), "SHLR": (0x4001, "n"), "ROTL": (0x4004, "n"), "ROTR": (0x4005, "n"),
    "SHLL2": (0x4008, "n"), "SHLR2": (0x4009, "n"), "DT": (0x4010, "n"), "CMPPZ": (0x4011, "nn"),
    "CMPPL": (0x4015, "nn"), "SHLL8": (0x4018, "n"), "SHLR8": (0x4019, "n"), "SHAL": (0x4020, "n"),
    "SHAR": (0x4021, "n"), "ROTCL": (0x4024, "n"), "ROTCR": (0x4025, "n"), "SHLL16": (0x4028, "n"),
    "SHLR16": (0x4029, "n"), "MOVT": (0x0029, "n"),
    "STCSR": (0x0002, "n"), "STCGBR": (0x0012, "n"), "STCVBR": (0x0022, "n"),
    "STSMACH": (0x000A, "n"), "STSMACL": (0x001A, "n"), "STSPR": (0x002A, "n"),
    "LDCSR": (0x400E, "m8"), "LDCGBR": (0x401E, "m8"), "LDCVBR": (0x402E, "m8"),
    "LDSMACH": (0x400A, "m8"), "LDSMACL": (0x401A, "m8"), "LDSPR": (0x402A, "m8"),
    "CLRT": (0x0008, "z"), "NOP": (0x0009, "z"), "SETT": (0x0018, "z"), "DIV0U": (0x0019, "z"),
    "CLRMAC": (0x0028, "z"),
    "ADDI": (0x7000, "i8n"), "MOVI": (0xE000, "i8n"),
    "CMPIM": (0x8800, "i8"), "TSTI": (0xC800, "i8"), "ANDI": (0xC900, "i8"), "XORI": (0xCA00, "i8"),
    "ORI": (0xCB00, "i8"),
    # memory: @Rn, @-Rn, @Rm+
    "MOVBS": (0x2000, "st1"), "MOVWS": (0x2001, "st2"), "MOVLS": (0x2002, "st4"),
    "MOVBM": (0x2004, "dec1"), "MOVWM": (0x2005, "dec2"), "MOVLM": (0x2006, "dec4"),
    "MOVBL": (0x6000, "ld1"), "MOVWL": (0x6001, "ld2"), "MOVLL": (0x6002, "ld4"),
    "MOVBP": (0x6004, "inc1"), "MOVWP": (0x6005, "inc2"), "MOVLP": (0x6006, "inc4"),
    "TAS": (0x401B, "tas"),
    # @(R0,Rn)
    "MOVBS0": (0x0004, "r0st1"), "MOVWS0": (0x0005, "r0st2"), "MOVLS0": (0x0006, "r0st4"),
    "MOVBL0": (0x000C, "r0ld1"), "MOVWL0": (0x000D, "r0ld2"), "MOVLL0": (0x000E, "r0ld4"),
    # @(disp,Rn)
    "MOVLS4": (0x1000, "dst4"), "MOVLL4": (0x5000, "dld4"),
    "MOVBS4": (0x8000, "d0st1"), "MOVWS4": (0x8100, "d0st2"), "MOVBL4": (0x8400, "d0ld1"),
    "MOVWL4": (0x8500, "d0ld2"),
    # GBR
    "MOVBSG": (0xC000, "gst1"), "MOVWSG": (0xC100, "gst2"), "MOVLSG": (0xC200, "gst4"),
    "MOVBLG": (0xC400, "gld1"), "MOVWLG": (0xC500, "gld2"), "MOVLLG": (0xC600, "gld4"),
    "TSTM": (0xCC00, "gr0"), "ANDM": (0xCD00, "gr0"), "XORM": (0xCE00, "gr0"), "ORM": (0xCF00, "gr0"),
    # system registers to and from memory
    "STSMMACH": (0x4002, "dec4n"), "STSMMACL": (0x4012, "dec4n"), "STSMPR": (0x4022, "dec4n"),
    "STCMSR": (0x4003, "dec4n"), "STCMGBR": (0x4013, "dec4n"), "STCMVBR": (0x4023, "dec4n"),
    "LDSMMACH": (0x4006, "inc4m"), "LDSMMACL": (0x4016, "inc4m"), "LDSMPR": (0x4026, "inc4m"),
    "LDCMSR": (0x4007, "inc4m"), "LDCMGBR": (0x4017, "inc4m"), "LDCMVBR": (0x4027, "inc4m"),
    "MAC_W": (0x400F, "mac2"), "MAC_L": (0x000F, "mac4"),
    # PC-relative
    "MOVWI": (0x9000, "pcw"), "MOVLI": (0xD000, "pcl"), "MOVA": (0xC700, "mova"),
    # branches
    "BT": (0x8900, "bc"), "BF": (0x8B00, "bc"), "BTS": (0x8D00, "bcs"), "BFS": (0x8F00, "bcs"),
    "BRA": (0xA000, "bra"), "BSR": (0xB000, "bra"), "JMP": (0x402B, "jmp"), "JSR": (0x400B, "jmp"),
    "BRAF": (0x0023, "braf"), "BSRF": (0x0003, "braf"), "RTS": (0x000B, "rts"), "RTE": (0x002B, "rte"),
    "TRAPA": (0xC300, "trapa"),
}
EXCLUDED = {"SLEEP": "waits for an interrupt; test-ROM mode has none"}
SIMPLE = ("nm", "nmr", "n", "nn", "z", "i8n", "i8")
MEMORY = ("st", "dec", "ld", "inc", "tas", "r0", "dst", "dld", "d0", "g", "mac")


class Gen:
    def __init__(self, seed, div1_distinct=False):
        self.r = random.Random(seed)
        self.div1_distinct = div1_distinct
        self.a = Asm()
        self.nlab = 0

    def lab(self):
        self.nlab += 1
        return "L%d" % self.nlab

    def reg(self, lo=0, hi=14, avoid=()):
        return self.r.choice([x for x in range(lo, hi + 1) if x not in avoid])

    def ram(self, size, room=0):
        return (self.r.randrange(RAM_LO + room, RAM_HI) // size) * size

    def simple(self, slot=False):
        """A register or immediate instruction, or (outside slots) one from MEMORY."""
        names = [k for k, (_, kind) in F.items() if kind in SIMPLE]
        self.emit(self.r.choice(names))

    def emit(self, name, slot_setup=None):
        """Emit one form with its set-up. slot_setup: called to emit the set-up only (returns
        the instruction word) when the instruction goes in a delay slot."""
        op, kind = F[name]
        r, a = self.r, self.a
        n, m = self.reg(), self.reg(0, 15)
        if name == "DIV1" and self.div1_distinct and m == n:
            m = self.reg(0, 15, avoid=(n,))    # Y1: DIV1 Rn,Rn differs by design (plan, Y1)
        if kind in ("nm", "nmr"):
            return self.put(op | n << 8 | m << 4, slot_setup)
        if kind in ("n", "nn"):
            return self.put(op | n << 8, slot_setup)
        if kind == "m8":                   # LDC/LDS Rm: Rm in bits 8-11
            return self.put(op | m << 8, slot_setup)
        if kind == "z":
            return self.put(op, slot_setup)
        if kind == "i8n":
            return self.put(op | n << 8 | r.randrange(256), slot_setup)
        if kind == "i8":
            return self.put(op | r.randrange(256), slot_setup)
        size = int(kind[-1]) if kind[-1] in "124" else 4
        if kind.startswith(("st", "ld")):
            p = self.reg(1)
            a.load32(p, self.ram(size))
            d = self.reg(0, 14)
            word = op | (p << 8 | d << 4 if kind.startswith("st") else d << 8 | p << 4)
            return self.put(word, slot_setup)
        if kind.startswith("dec") and kind != "dec4n":
            p = self.reg(1)
            a.load32(p, self.ram(size, 64))
            d = self.reg(0, 14, avoid=(p,))
            return self.put(op | p << 8 | d << 4, slot_setup)
        if kind.startswith("inc") and kind != "inc4m":
            p = self.reg(1)
            a.load32(p, self.ram(size))
            d = self.reg(0, 14, avoid=(p,))
            return self.put(op | d << 8 | p << 4, slot_setup)
        if kind == "dec4n":
            p = self.reg(1)
            a.load32(p, self.ram(4, 64))
            return self.put(op | p << 8, slot_setup)
        if kind == "inc4m":
            p = self.reg(1)
            a.load32(p, self.ram(4))
            return self.put(op | p << 8, slot_setup)
        if kind == "tas":
            p = self.reg(1)
            a.load32(p, self.ram(1))
            return self.put(op | p << 8, slot_setup)
        if kind.startswith("r0"):          # @(R0,Rn): R0 = small offset, Rn = base
            p = self.reg(1)
            a.load32(0, r.randrange(0, 256) // size * size)
            a.load32(p, self.ram(size))
            d = self.reg(0, 14) if kind.startswith("r0st") else self.reg(0, 14)
            word = op | (p << 8 | d << 4 if kind.startswith("r0st") else d << 8 | p << 4)
            return self.put(word, slot_setup)
        if kind in ("dst4", "dld4"):       # MOV.L Rm,@(disp,Rn) / MOV.L @(disp,Rm),Rn
            p = self.reg(1)
            a.load32(p, self.ram(4))
            d, disp = self.reg(0, 14), r.randrange(16)
            word = op | (p << 8 | d << 4 if kind == "dst4" else d << 8 | p << 4) | disp
            return self.put(word, slot_setup)
        if kind.startswith("d0"):          # MOV.B/W R0,@(disp,Rn) / @(disp,Rm),R0: Rn in 4-7
            p = self.reg(1)
            a.load32(p, self.ram(size))
            return self.put(op | p << 4 | r.randrange(16), slot_setup)
        if kind.startswith("g"):           # GBR forms
            g = self.reg(1)
            self.a.loaded.add(g)
            a.load32(g, self.ram(4))
            a.w(0x401E | g << 8)           # LDC Rg,GBR
            if kind == "gr0":
                a.load32(0, r.randrange(256))
            return self.put(op | r.randrange(256), slot_setup)
        if kind.startswith("mac"):
            p = self.reg(1)
            q = self.reg(1, 14, avoid=(p,))
            a.load32(p, self.ram(size))
            a.load32(q, self.ram(size))
            return self.put(op | p << 8 | q << 4, slot_setup)
        if kind == "pcw":
            return self.put(op | n << 8 | r.randrange(256), None)
        if kind == "pcl":
            return self.put(op | n << 8 | r.randrange(256), None)
        if kind == "mova":
            return self.put(op | r.randrange(256), None)
        return self.branch(name, op, kind)

    def put(self, word, slot_setup):
        if slot_setup is not None:
            return word                    # caller places it in the delay slot
        self.a.w(word)
        return None

    def slot(self):
        """Set-up for a delay-slot instruction (emitted now). Returns the instruction word and
        the registers the set-up loaded, which the branch's own set-up must leave alone."""
        kinds = SIMPLE + ("st1", "ld4", "inc2", "dec4", "r0ld1", "dld4", "d0st2", "gst4")
        name = self.r.choice([k for k, (_, kd) in F.items() if kd in kinds])
        self.a.loaded = set()
        word = self.emit(name, slot_setup=True)
        return word, set(self.a.loaded)

    def junk(self):
        for _ in range(self.r.randrange(4)):
            self.simple()

    def branch(self, name, op, kind):
        r, a = self.r, self.a
        end = self.lab()
        if kind == "bc":                   # BT/BF: no delay slot
            a.branch(op, end, 8)
            self.junk()
        elif kind in ("bcs", "bra"):
            sw, _ = self.slot()
            a.branch(op, end, 8 if kind == "bcs" else 12)
            a.w(sw)
            self.junk()
        elif kind == "jmp":
            sw, used = self.slot()
            j = self.reg(1, 14, avoid=used)
            a.load32(j, end)
            a.w(op | j << 8)
            a.w(sw)
            self.junk()
        elif kind == "braf":
            sw, used = self.slot()
            j = self.reg(1, 14, avoid=used)
            a.load32(j, end, "rel", a.pc + (12 if a.pc % 4 == 0 else 10))
            a.w(op | j << 8)
            a.w(sw)
            self.junk()
        elif kind == "rts":
            sw, used = self.slot()
            j = self.reg(1, 14, avoid=used)
            a.load32(j, end)
            a.w(0x402A | j << 8)           # LDS Rj,PR
            a.w(op)
            a.w(sw)
            self.junk()
        elif kind == "rte":
            sw, used = self.slot()
            j = self.reg(1, 14, avoid=used)
            a.load32(j, r.randrange(1 << 32) & 0x3F3)    # SR: M, Q, I3-I0, S, T
            a.w(0x2F06 | j << 4)           # MOV.L Rj,@-R15
            a.load32(j, end)
            a.w(0x2F06 | j << 4)
            a.w(op)
            a.w(sw)
            self.junk()
        elif kind == "trapa":
            j = self.reg(1)
            a.load32(j, 0)
            a.w(0x402E | j << 8)           # LDC Rj,VBR
            a.w(op | r.randrange(2, 256))
        a.label(end)

    def program(self, extra):
        r, a = self.r, self.a
        for reg in range(15):
            a.load32(reg, r.randrange(1 << 32))
        g = self.reg(1)
        a.load32(g, self.ram(4))
        a.w(0x401E | g << 8)
        names = list(F)
        r.shuffle(names)
        names += [r.choice(list(F)) for _ in range(extra)]
        for name in names:
            self.emit(name)
        a.label("stop")
        stop = a.pc
        a.w(0xAFFE)                        # BRA $
        a.w(NOP)
        for _ in range(512):               # room for MOV.W/MOV.L @(disp,PC) near the end
            a.w(r.randrange(1 << 16))
        a.finish()
        img = bytearray(ENTRY + 2 * len(a.h))
        img[0:8] = struct.pack(">II", ENTRY, SP_INIT)
        for v in range(2, 256):
            img[4 * v:4 * v + 4] = struct.pack(">I", TRAP)
        img[TRAP:TRAP + 4] = struct.pack(">HH", 0x002B, NOP)   # RTE; NOP
        for i, h in enumerate(a.h):
            img[ENTRY + 2 * i:ENTRY + 2 * i + 2] = struct.pack(">H", h)
        return bytes(img), stop


def ref_decoder(ref):
    """opcode -> handler name, from the reference's sh.cpp tables and sh2.cpp's overrides."""
    src = (Path(ref) / "src/mame/cpu/sh.cpp").read_text()

    def table(fn):
        body = re.search(r"void sh_common_execution::%s\(.*?\n\{(.*?)\n\}" % fn, src, re.S).group(1)
        return {int(k, 0): v for k, v in re.findall(r"case\s+(0x[0-9a-f]+|\d+):\s*(\w+)\(", body)}

    top = table("execute_one")
    sub = {f: table(f) for f in ("op0010", "op0011", "op0110", "op1000", "op1100",
                                  "execute_one_0000", "execute_one_4000")}

    def dec(op):
        h = top.get(op >> 12, "ILLEGAL")
        if h in ("op0010", "op0011", "op0110"):
            return sub[h][op & 15]
        if h in ("op1000", "op1100"):
            return sub[h][(op >> 8) & 15]
        if h in ("execute_one_0000", "execute_one_4000"):
            return sub[h][op & 0x3F]
        if h == "execute_one_f000":
            return "ILLEGAL"
        return h
    return dec


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    g = sp.add_parser("gen")
    g.add_argument("seed", type=int)
    g.add_argument("out")
    g.add_argument("--extra", type=int, default=150)
    g.add_argument("--div1-distinct", action="store_true",
                   help="never DIV1 Rn,Rn (MAME and srg320 differ there; see the plan's Y1 row)")
    c = sp.add_parser("coverage")
    c.add_argument("ref")
    c.add_argument("traces", nargs="+")
    args = ap.parse_args()
    if args.cmd == "gen":
        img, stop = Gen(args.seed, args.div1_distinct).program(args.extra)
        Path(args.out).write_bytes(img)
        print("%06x" % stop)
        return
    dec = ref_decoder(args.ref)
    names = {dec(op) for op in range(0x10000)} - {"ILLEGAL"}
    seen = {}
    for t in args.traces:
        with open(t) as f:
            for line in f:
                if line.startswith("I "):
                    h = dec(int(line.split()[2], 16))
                    seen[h] = seen.get(h, 0) + 1
    missing = sorted(names - set(seen))
    print("reference handlers: %d (ILLEGAL not counted); retired: %d; missing: %s" % (
        len(names), len(names & set(seen)), ", ".join(
            "%s (%s)" % (m, EXCLUDED.get(m, "not generated")) for m in missing) or "none"))
    unknown = set(F) - names
    if unknown:
        print("generator forms not in the reference decoder: %s" % ", ".join(sorted(unknown)))


if __name__ == "__main__":
    main()
