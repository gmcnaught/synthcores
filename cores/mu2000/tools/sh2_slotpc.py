#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""A test image with PC-relative instructions (MOVA, MOV.W/MOV.L @(disp,PC)) in the delay slots
of taken branches (BRA, BSR, BT/S, JMP, RTS, BRAF), each followed by an instruction that stores
the loaded value, so the reference and the HDL can be compared on what the slot instruction saw.

  sh2_slotpc.py OUT.bin      prints the stop PC
"""
import struct
import sys

ENTRY, SP = 0x1000, 0x43FFF0
h = []
pc = lambda: ENTRY + 2 * len(h)


def w(v):
    h.append(v & 0xFFFF)


# R8 = 0x404000, the store pointer
w(0xD801); w(0xA003); w(0x0009); w(0x0009); w(0x0040); w(0x4000)   # MOV.L @(1,PC),R8: literal at 1008
cases = ["BRA", "BSR", "BTS", "JMP", "BRAF", "RTS"]
slots = [0xC704, 0x9104, 0xD104]    # MOVA @(4,PC),R0 ; MOV.W @(4,PC),R1 ; MOV.L @(4,PC),R1
for name in cases:
    for slot in slots:
        if name == "BTS":
            w(0x0018)                                   # SETT
        if name in ("JMP", "RTS"):
            # MOV.L @(1,PC),R2; BRA +; NOP; literal=target  -> target is 8 instructions later
            a = pc()
            w(0xD201); w(0xA003 if a % 4 == 0 else 0xA002); w(0x0009)
            if a % 4 == 0:
                w(0x0009)
            lit = len(h); w(0); w(0)
            if name == "RTS":
                w(0x422A)                               # LDS R2,PR
            br = len(h)
            w(0x422B if name == "JMP" else 0x000B)
        elif name == "BRAF":
            a = pc()
            w(0xD201); w(0xA003 if a % 4 == 0 else 0xA002); w(0x0009)
            if a % 4 == 0:
                w(0x0009)
            lit = len(h); w(0); w(0)
            br = len(h)
            w(0x0223)                                   # BRAF R2
        else:
            br = len(h)
            w({"BRA": 0xA000, "BSR": 0xB000, "BTS": 0x8D00}[name])
        w(slot)
        for _ in range(6):                              # skipped by the branch
            w(0x0009)
        tgt = pc()
        if name in ("JMP", "RTS"):
            h[lit], h[lit + 1] = tgt >> 16, tgt & 0xFFFF
        elif name == "BRAF":
            d = (tgt - (ENTRY + 2 * br + 4)) & 0xFFFFFFFF
            h[lit], h[lit + 1] = d >> 16, d & 0xFFFF
        else:
            d = (tgt - (ENTRY + 2 * br + 4)) // 2
            h[br] |= d & (0xFF if name == "BTS" else 0xFFF)
        # store R0 and R1: MOV.L R0,@R8 ; MOV.L R1,@(4,R8) ; ADD #8,R8
        w(0x2802); w(0x1811); w(0x7808)
        w(0xE000); w(0xE100)                            # MOV #0,R0 ; MOV #0,R1
stop = pc()
w(0xAFFE); w(0x0009)
for i in range(64):                                     # data the PC-relative loads find
    w(0x1100 + i)
img = bytearray(ENTRY + 2 * len(h))
img[0:8] = struct.pack(">II", ENTRY, SP)
for i, v in enumerate(h):
    img[ENTRY + 2 * i:ENTRY + 2 * i + 2] = struct.pack(">H", v)
with open(sys.argv[1], "wb") as f:
    f.write(img)
print("%06x" % stop)
