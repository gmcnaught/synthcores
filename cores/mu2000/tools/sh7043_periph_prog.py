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
- the SCI0/SCI1 registers (bytes; with MU2000_SCI_LOOP=1 each transmit line drives the other's
  receive line): asynchronous mode with the internal clock only (CA = 0, CKE = 0, as the
  firmware), 7/8 bits, parity, 1/2 stop bits, small BRR so frames are short, every SCR enable
  (TIE, RIE, TE, RE, TEIE), TDR writes, SSR writes that start transmission and clear flags, SSR
  and RDR reads; SMR/BRR written only with TE and RE off, as the manual requires;
- the die-A A/D pair (R11 = FFFF8400 for ADDR, R12 = FFFF8410 for ADCSR/ADCR: MOV.B's displacement is 4 bits): ADCSR0/1 writes (CH, SCAN, ADST, ADIE, ADF cleared after a
  read), ADCR writes, ADDR reads as words and bytes, ADCSR reads; scans with ADIE off are the
  reference's "free running" path, with ADIE on they run conversion events;
- ports A and E and the PFC (R13 = FFFF8380, R14 = FFFF83B0): DR and IOR words and bytes, PFC
  registers, reads as bytes, words and longs (port E is the board's LCD bus, port A its SmartMedia
  and dial lines: the board model sees the writes);
- the BSC (through R2): BCR2 (idle cycles, CS assert extension), WCR1 (waits), DCR (DRAM page
  mode, RAS down, cycle counts, column bits) and the refresh timer (RTCSR, RTCNT, RTCOR; refresh periods of 66 cycles or more, as a real setting), and
  accesses that the bus-timing check prices: DRAM (01000000) words, bytes and longs at random rows,
  the board's CS3 latches (key rows and LEDs at C80000, E00000, D80000; IW3 after the reads),
  HD44780 bus cycles on port E (commands and data, E high then low; reads of the busy flag and
  data with the data lines as inputs) and CS2 reads (the master SWP30's registers);
- the SCI4 (F00000, through R2): data mode (divisor, transmit FIFO), divisors 1-4 so frames end
  within the run, FIFO writes, transmit enables, status, data and reset reads, target writes;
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
# SCI: R9 = SCI0 (81A0), R10 = SCI1 (81B0); SMR 0, BRR 1, SCR 2, TDR 3, SSR 4, RDR 5
SCI_BASES = {0: (9, 0xFFFF81A0), 1: (10, 0xFFFF81B0)}


def sci_access(a, ch, off, write, value=0):
    rn = SCI_BASES[ch][0]
    if write:
        a.w(0xE000 | (value & 0xFF))                         # MOV #v,R0 (low 8 bits are what a byte write keeps)
        a.w(0x8000 | rn << 4 | off)                          # MOV.B R0,@(off,Rn)
    else:
        a.w(0x8400 | rn << 4 | off)                          # MOV.B @(off,Rn),R0


ADC = 0xFFFF8400


def delay(a, n):
    """MOV #n,R2; DT R2; BF back (about 3n cycles plus fetch waits)"""
    a.w(0xE200 | n)
    lab = "d%d" % len(a.h)
    a.label(lab)
    a.w(0x4210)
    a.branch(0x8B00, lab, 8)


def adc_op(a, rnd, adcsr):
    """one random A/D operation through R11/R12. adcsr holds the program's view of each ADCSR
    (without ADF). As the manual asks (section 16), CH and SCAN change only with ADST cleared and
    the conversion stopped: before any CH/SCAN change ADST is cleared and the program waits out a
    pending scan (4 channels at most 64 cycles each), even when ADST was already written 0 (a scan
    with ADIE keeps running to its end channel)."""
    k = rnd.random()
    u = rnd.randrange(2)
    if k < 0.3:                                              # ADCSR write
        v = rnd.randrange(4) | rnd.choice([0, 0x10]) | rnd.choice([0, 0x20, 0x20]) | rnd.choice([0, 0x40])
        if (v & 0x13) != (adcsr[u] & 0x13):                 # even with ADST already written 0: a scan may still finish
            a.w(0xE000 | (adcsr[u] & 0x53))                  # ADST off, CH/SCAN/ADIE kept
            a.w(0x8000 | 12 << 4 | u)
            delay(a, 127)
            delay(a, 127)
        adcsr[u] = v & 0x73
        if rnd.random() < 0.3:
            a.w(0x8400 | 12 << 4 | u)                        # MOV.B @(ADCSR,R12),R0: read ADF first
            v |= rnd.choice([0, 0x80])
        a.w(0xE000 | (v & 0xFF))
        a.w(0x8000 | 12 << 4 | u)                            # MOV.B R0,@(ADCSR,R12)
    elif k < 0.38:                                           # ADCR write
        a.w(0xE000 | rnd.randrange(0x80))
        a.w(0x8000 | 12 << 4 | (2 + u))                      # MOV.B R0,@(ADCR,R12)
    elif k < 0.75:                                           # ADDR read, word or byte
        ch = rnd.randrange(8)
        if rnd.random() < 0.7:
            a.w(0x8500 | 11 << 4 | ch)                       # MOV.W @(2ch,R11),R0
        else:
            a.w(0x8400 | 11 << 4 | (2 * ch + rnd.randrange(2)))
    elif k < 0.85:                                           # ADCSR pair as a word
        a.w(0x8500 | 12 << 4)                                # MOV.W @(0,R12),R0: ADCSR0/1
    else:
        a.w(0x8400 | 12 << 4 | rnd.randrange(4))


# (base register, offset) of the port/PFC 16-bit halves, and whether a word read of it is long-capable
PORT_HALVES = [(13, 0x00), (13, 0x02), (13, 0x04), (13, 0x06), (13, 0x08), (13, 0x0C), (13, 0x0E),
               (13, 0x18), (13, 0x1A), (13, 0x1C), (14, 0x00), (14, 0x04), (14, 0x08), (14, 0x0A), (14, 0x18)]


def port_op(a, rnd):
    rn, off = rnd.choice(PORT_HALVES)
    k = rnd.random()
    if k < 0.35:                                             # word write
        a.load32(0, rnd.choice([rnd.randrange(0x10000), 0, 0xFFFF, 0x00FF]))
        a.w(0x8100 | rn << 4 | off >> 1)                     # MOV.W R0,@(off,Rn)
    elif k < 0.5:                                            # byte write
        b = rnd.randrange(2)
        a.w(0xE000 | rnd.randrange(0x100))
        a.w(0x8000 | rn << 4 | (off + b))                    # MOV.B R0,@(off+b,Rn)
    elif k < 0.75:
        a.w(0x8500 | rn << 4 | off >> 1)                     # MOV.W @(off,Rn),R0
    elif k < 0.9:
        a.w(0x8400 | rn << 4 | (off + rnd.randrange(2)))     # MOV.B @(off+b,Rn),R0
    else:                                                    # a long register (PADR, PAIOR, PACRL, PBCR, PECR)
        rn, off = rnd.choice([(13, 0x00), (13, 0x04), (13, 0x0C), (13, 0x18), (14, 0x08)])
        a.w(0x5000 | rn << 4 | off >> 2)                     # MOV.L @(off,Rn),R0


def bsc_op(a, rnd):
    k = rnd.random()
    if k < 0.3:                                              # a BSC register (R2 = FFFF8620)
        off, v = rnd.choice([
            (0x02, rnd.choice([0x400C, 0x0000, 0xC00C, 0x800F, rnd.randrange(0x10000)])),   # BCR2
            (0x04, rnd.choice([0x2322, 0x0000, 0x1111, rnd.randrange(0x10000)])),           # WCR1
            (0x0A, rnd.choice([0xC534, 0x0034, 0x8020, 0x4010, rnd.randrange(0x10000)])),   # DCR
            (0x0C, rnd.choice([0x0006, 0x000A, 0x0002, 0x0000, 0x0007])),                   # RTCSR
            (0x0E, rnd.choice([0, 0, 3, 0x40])),                                            # RTCNT
            (0x10, rnd.choice([0x00D2, 0x0020, 0x0050]))])                                  # RTCOR (period >= 66 cycles)
        a.load32(2, 0xFFFF8620)
        a.load32(0, v)
        a.w(0x8100 | 2 << 4 | off >> 1)                      # MOV.W R0,@(off,R2)
    elif k < 0.5:                                            # DRAM: random rows, words/bytes/longs
        addr = 0x01000000 + rnd.randrange(0, 0x80000, 2)
        size = rnd.choice([1, 2, 4])
        addr &= ~(size - 1)
        a.load32(2, addr)
        if rnd.random() < 0.5:
            a.w({1: 0x6020, 2: 0x6021, 4: 0x6022}[size])     # MOV.x @R2,R0
        else:
            a.w({1: 0x2200, 2: 0x2201, 4: 0x2202}[size])     # MOV.x R0,@R2
    elif k < 0.65:                                           # CS3: the board's latches
        a.load32(2, rnd.choice([0x00C80000, 0x00C80000, 0x00E00000, 0x00D80000]))
        if rnd.random() < 0.6:
            a.w(0x6020)                                      # MOV.B @R2,R0 (key rows / D80000; IW3)
        else:
            a.w(0xE000 | rnd.randrange(0x100))
            a.w(0x2200)                                      # MOV.B R0,@R2 (row select, LEDs, D80000)
    elif k < 0.95:                                           # an LCD bus cycle on port E: E high, then low
        a.load32(0, 0xFFFF)
        a.w(0x8100 | 14 << 4 | 0x04 >> 1)                    # PEIOR = FFFF: all outputs
        hi = rnd.choice([0x38, 0x80 | rnd.randrange(0x68), 0x40 | rnd.randrange(0x40), 0x0C, 0x06, 0x01,
                         0x02, 0x14, 0x18, rnd.randrange(0x100)]) << 8
        rs = rnd.choice([0, 4])
        if not rs and (hi >> 13) == 0b001:                   # function set: keep the 8-bit bus (DL = 1),
            hi |= 0x10 << 8                                  # as the firmware does (4-bit mode not built)
        a.load32(0, hi | rs | 0x10)                          # E = 1, R/W = 0
        a.w(0x8100 | 14 << 4)                                # MOV.W R0,@(0,R14): PEDR
        a.load32(0, hi | rs)
        a.w(0x8100 | 14 << 4)                                # E falls: the controller latches
        if rnd.random() < 0.5:                               # a read cycle: R/W = 1, E = 1, input data
            a.load32(0, 0x00FF)
            a.w(0x8100 | 14 << 4 | 0x04 >> 1)                # PEIOR: data bits inputs
            a.load32(0, rnd.choice([0, 4]) | 0x11)
            a.w(0x8100 | 14 << 4)
            a.w(0x8500 | 14 << 4)                            # MOV.W @(0,R14),R0: busy flag / data
            a.w(0xE000)
            a.w(0x8100 | 14 << 4)
    else:                                                    # CS2: the master SWP30's registers (a read)
        a.load32(2, 0x00800000 + rnd.randrange(0, 0x2000, 2))
        a.w(0x6021)                                          # MOV.W @R2,R0


def sci4_op(a, rnd):
    c = rnd.randrange(4)
    k = rnd.random()
    if k < 0.08:                                             # the target select
        a.load32(2, 0xF00020)
        a.w(0xE000 | rnd.randrange(0x100))
        a.w(0x2200)                                          # MOV.B R0,@R2
        return
    a.load32(2, 0xF00000 + 8 * c)
    if k < 0.2:                                              # data mode
        a.w(0xE000 | rnd.choice([0x80, 0x02, 0x03, 0x01, 0x00, 0x82]))
        a.w(0x8000 | 2 << 4 | 3)                             # MOV.B R0,@(3,R2)
    elif k < 0.3:                                            # divisor: data mode 80, data, data mode 02
        a.w(0xE080)
        a.w(0x8000 | 2 << 4 | 3)
        a.w(0xE000 | rnd.choice([1, 2, 3, 4]))
        a.w(0x8000 | 2 << 4 | 0)
        a.w(0xE002)
        a.w(0x8000 | 2 << 4 | 3)
    elif k < 0.5:                                            # data (FIFO write, or the divisor)
        a.w(0xE000 | rnd.randrange(0x100))
        a.w(0x8000 | 2 << 4 | 0)
    elif k < 0.62:                                           # enable
        a.w(0xE000 | rnd.choice([0, 2, 6, 1, 3, 2]))
        a.w(0x8000 | 2 << 4 | 1)
    else:                                                    # reads: data, enable, status, data mode, reset
        a.w(0x8400 | 2 << 4 | rnd.choice([0, 1, 2, 2, 2, 3, 5, 4, 6]))


def sci_op(a, rnd, scr):
    """one random SCI operation; scr holds the program's view of each SCR."""
    ch = rnd.randrange(2)
    k = rnd.random()
    if k < 0.08:                                             # reconfigure: TE/RE off, SMR, BRR, then SCR
        smr = rnd.choice([0x00, 0x00, 0x40, 0x20, 0x30, 0x08, 0x28, 0x01])
        brr = rnd.choice([0, 1, 2, 3, 5, 9])
        both = rnd.random() < 0.7                            # the same format on both: frames arrive whole
        for c in ([0, 1] if both else [ch]):
            sci_access(a, c, 2, True, scr[c] & 0xCC)
            sci_access(a, c, 0, True, smr)
            sci_access(a, c, 1, True, brr)
            scr[c] = rnd.choice([0x70, 0x30, 0xF4, 0x74, 0xB0, 0x60, 0x50, 0x20, 0x10, 0xF0, 0x34])
            sci_access(a, c, 2, True, scr[c])
    elif k < 0.18:                                           # SCR enables (CKE stays 0)
        scr[ch] = (rnd.randrange(0x100) & 0xF4) | (0x30 if rnd.random() < 0.6 else 0)
        sci_access(a, ch, 2, True, scr[ch])
    elif k < 0.45:                                           # TDR, then SSR with TDRE cleared: send
        sci_access(a, ch, 3, True, rnd.randrange(0x100))
        sci_access(a, ch, 4, False)
        sci_access(a, ch, 4, True, rnd.choice([0x7F, 0x78, 0x00, 0x3F, 0x47]))
    elif k < 0.55:                                           # SSR write: clear flags
        sci_access(a, ch, 4, False)
        sci_access(a, ch, 4, True, rnd.randrange(0x100))
    elif k < 0.7:
        sci_access(a, ch, 4, False)
    elif k < 0.85:                                           # RDR, then SSR with RDRF and errors cleared
        sci_access(a, ch, 5, False)
        if rnd.random() < 0.7:
            sci_access(a, ch, 4, False)
            sci_access(a, ch, 4, True, 0x87)
    else:
        sci_access(a, ch, rnd.choice([0, 1, 2, 3]), False)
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
    for rn, b in SCI_BASES.values():
        a.load32(rn, b)
    a.load32(11, ADC)
    a.load32(12, ADC + 0x10)
    a.load32(13, 0xFFFF8380)
    a.load32(14, 0xFFFF83B0)
    a.load32(2, 0xFFFF8620)               # RTCOR before any RTCSR write, as the firmware: a real refresh period
    a.load32(0, 0x00D2)
    a.w(0x8100 | 2 << 4 | 0x10 >> 1)
    scr = [0, 0]
    adcsr = [0, 0]
    for _ in range(ops):
        x = rnd.random()
        if x < 0.3:                       # SCI
            sci_op(a, rnd, scr)
            continue
        if x < 0.45:                      # A/D
            adc_op(a, rnd, adcsr)
            continue
        if x < 0.55:                      # ports, PFC
            port_op(a, rnd)
            continue
        if 0.75 <= x < 0.9:               # SCI4
            sci4_op(a, rnd)
            continue
        if x < 0.75:                      # BSC, priced accesses, board I/O
            bsc_op(a, rnd)
            continue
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
