#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Seeded SWP30 register streams for the AWM2 tests (milestone Y3, no ROMs).

Usage: swp30_stimgen.py SEED STIM_OUT WAVE_OUT [--seconds S] [--wave-mb N] [--dense FORMATS]

--dense keys on all 64 voices at the first sample and keeps them sounding (looped, no release,
both filters on as Chamberlin stages, routed to all 16 mixer outputs, pitch within an octave of
the sample rate), with the sample format drawn from FORMATS (e.g. 1 for 12-bit only, 0123): the
worst case of the voice and mixer stages, for clocks a sample (milestone Y3).

STIM_OUT is a text access list, one access per line, in sample order:
    <n> w <addr> <data>     write16(addr, data) once n samples exist (hex addr 000-FFF, data)
    <n> r <addr>            read16(addr), the value checked against the reference
    <n> m <i> <value>       MELI input i (0-15) = value (signed 32-bit hex), as from the other chip
    <n> end                 run until n samples exist
WAVE_OUT is random wave memory (power of two bytes; the SWP30 reads 32-bit words from it,
wrapping). The register map is S-MU2000's swp30_device::write16 (64 channels x 64 slots).

Covers: all four sample formats (8, 12, 16 bits, compressed with modes 0-3) and scaling, loops
with loop-size adjust, loop disable (one-shot ending in release), backwards reading, finetune,
pitch LFO (all four types, both depths) and amplitude LFO, the pitch EG (slots 0B/10), both
filter blocks in every mode with glides, the IIR pair, the envelope with all stages and
releases, mixer routing in all eight modes with attenuations from voices, the MEG return
registers (inputs 40-4F) and MELI (50-5F), key-on masks over all 64 channels, and reads of the
registers, the envelope status and the pitch-EG flag (internal port 0 and 4).
Without --meg the MEG is not programmed: its program stays zero, which leaves m20-m2F holding
the mixer's sends. --meg also programs it (the MEG slice of Y3): random 64-bit instructions over
every field (multiplier modes and inputs, t registers, the adder's four operations, shifts and
the three saturations, flag latches, conditional skips, every m and r write source including
the LFOs, the random draws and the reverb RAM, the index registers, memory reads and writes
with and without the index, absolute table reads), the constants, offsets, the 24 LFOs (all
types, shifts and phases), the memory map, region enables and clears, CPU reads and writes of
the reverb RAM, program rewrites while it runs, and reads of every MEG register.
"""
import argparse
import random

SR = 44100


class Gen:
    def __init__(self, seed, seconds):
        self.r = random.Random(seed)
        self.n = 0
        self.total = int(seconds * SR)
        self.out = []
        self.voices = {}          # channel -> keyed-on sample

    def w(self, chan, slot, data):
        self.out.append("%d w %03x %04x" % (self.n, ((chan & 0x3f) << 6) | slot, data & 0xffff))

    def wa(self, addr, data):
        self.out.append("%d w %03x %04x" % (self.n, addr & 0xfff, data & 0xffff))

    def rd(self, addr):
        self.out.append("%d r %03x" % (self.n, addr & 0xfff))

    def meli(self, i, v):
        self.out.append("%d m %d %08x" % (self.n, i, v & 0xffffffff))

    # ---- register values
    def filter_mode(self):
        r = self.r
        k = r.random()
        if k < 0.15:
            return 0                                 # off
        if k < 0.6:                                  # Chamberlin: bits 15-14 output, bit 12 resonance
            return (r.randrange(4) << 14) | (r.randrange(2) << 12)
        return r.choice([0x2, 0x3, 0x6, 0x7, 0xa, 0xb, 0xe, 0xf]) << 12

    def f_param(self):
        r = self.r
        return r.randrange(0x800) if r.random() < 0.8 else r.choice([0, 1, 0x7ff, 0x400])

    def level8(self):
        r = self.r
        return r.choice([0x00, 0xff, r.randrange(0x100), r.randrange(0x40), r.randrange(0x20)])

    def att_reg(self):
        r = self.r
        return (r.randrange(0x80) << 8) | r.randrange(0x100)

    def speed_target(self):
        r = self.r
        return (r.choice([r.randrange(0x100), r.randrange(0x30, 0x80), 0x7f, 0x00]) << 8) | r.randrange(0x100)

    def lfo_tsp(self):
        r = self.r
        return (r.randrange(4) << 14) | (r.randrange(0x40) << 8) | (r.randrange(2) << 7) | r.randrange(0x80)

    def pitch(self):
        r = self.r
        k = r.random()
        if k < 0.7:
            v = r.randrange(-0x1000, 0x800)
        elif k < 0.9:
            v = r.randrange(-0x2000, 0x2000)
        else:
            v = r.choice([0, -0x111, 0x1fff, -0x2000])
        return (v & 0x3fff) | (r.randrange(4) << 14)

    def iir_coefs(self):
        r = self.r
        if r.random() < 0.3:          # pass-through: a0 = 1.0 (3.13), others 0
            return [0x2000, 0, 0, 0x2000, 0, 0]
        if r.random() < 0.7:          # stable low-order values
            return [r.randrange(-0x2000, 0x2000) & 0xffff for _ in range(2)] + [r.randrange(-0x1800, 0x1800) & 0xffff] + \
                   [r.randrange(-0x2000, 0x2000) & 0xffff for _ in range(2)] + [r.randrange(-0x1800, 0x1800) & 0xffff]
        return [r.randrange(0x10000) for _ in range(6)]   # anything: the block saturates

    def wave_regs(self, wave_words):
        r = self.r
        fmt = r.choice([0, 1, 2, 3, 3])
        scale = r.choice([0, 0, r.randrange(8)]) if fmt != 3 else r.randrange(8)
        cmode = r.randrange(4)
        adr = r.randrange(wave_words)
        pre = r.choice([0, r.randrange(1, 64), r.randrange(64, 20000)])
        size = r.choice([r.randrange(1, 32), r.randrange(32, 4000), r.randrange(4000, 60000), 0])
        loop_off = 1 if r.random() < 0.15 else 0
        adjust = r.randrange(0x40) if r.random() < 0.3 else 0
        back = 1 if (r.random() < 0.12 and fmt != 3) or r.random() < 0.01 else 0
        ft = r.randrange(0x80) if r.random() < 0.3 else 0
        start = (loop_off << 30) | (adjust << 24) | pre
        loop = (back << 31) | (ft << 24) | size
        address = (fmt << 30) | (scale << 27) | (cmode << 25) | adr
        return start, loop, address

    def mixer_regs(self, chan, base=0x32):
        r = self.r
        vol0 = (r.randrange(0x40) << 8) | r.randrange(0x40)
        vol1 = (r.randrange(0x40) << 8) | r.randrange(0x100)
        vol2 = (r.randrange(0x100) << 8) | r.randrange(0x40)
        route = [0, 0, 0]
        for out in r.sample(range(16), r.randrange(0, 5)):
            mode = r.randrange(1, 8)
            for b in range(3):
                if (mode >> (2 - b)) & 1:
                    route[b] |= 1 << out
        for i, v in enumerate([vol0, vol1, vol2] + route):
            self.w(chan, base + i, v)

    def note_on(self, chans, wave_words):
        r = self.r
        for c in chans:
            self.w(c, 0x00, self.filter_mode() | self.f_param())
            self.w(c, 0x01, (r.randrange(0x80) << 8) | self.level8())
            self.w(c, 0x02, (self.filter_mode() & 0xf800) | self.f_param())
            self.w(c, 0x03, (0x50 << 8) | self.level8() if r.random() < 0.7 else (r.randrange(0x80) << 8) | self.level8())
            self.w(c, 0x04, r.randrange(0x20) << 11)
            self.w(c, 0x05, r.choice([0, r.randrange(0x80)]))
            self.w(c, 0x06, (r.choice([r.randrange(0x100), r.randrange(0x40, 0x80)]) << 8) | r.choice([0, r.randrange(0x100)]))
            self.w(c, 0x07, self.speed_target())
            self.w(c, 0x08, self.speed_target())
            self.w(c, 0x09, (r.randrange(0x80) << 8) | r.choice([0, r.randrange(0x40), r.randrange(0x100)]))
            self.w(c, 0x0a, self.lfo_tsp() if r.random() < 0.6 else 0)
            self.w(c, 0x0b, r.randrange(0x80) << 8)
            self.w(c, 0x10, self.pitch() if r.random() < 0.4 else 0)
            self.w(c, 0x11, self.pitch())
            start, loop, address = self.wave_regs(wave_words)
            self.w(c, 0x12, start >> 16)
            self.w(c, 0x13, start)
            self.w(c, 0x14, loop >> 16)
            self.w(c, 0x15, loop)
            self.w(c, 0x16, address >> 16)
            self.w(c, 0x17, address)
            co = self.iir_coefs()
            for slot, v in zip((0x24, 0x20, 0x22, 0x2a, 0x28, 0x26), co):
                self.w(c, slot, v)
            if r.random() < 0.5:
                self.mixer_regs(c)
        mask = 0
        for c in chans:
            mask |= 1 << c
        for i, a in enumerate((0x1cf, 0x1ce, 0x18f, 0x18e)):
            part = (mask >> (16 * i)) & 0xffff
            if part or r.random() < 0.3:
                self.wa(a, part)
        self.wa(0x20e, 0)
        for c in chans:
            self.voices[c] = self.n

    def tweak(self, wave_words):
        r = self.r
        if not self.voices:
            return
        c = r.choice(list(self.voices))
        k = r.random()
        if k < 0.15:
            self.w(c, 0x11, self.pitch())
        elif k < 0.3:
            self.w(c, 0x00, (r.randrange(0x10000) & 0xf800 if r.random() < 0.2 else self.filter_mode()) | self.f_param())
            self.w(c, 0x01, (r.randrange(0x80) << 8) | self.level8())
        elif k < 0.38:
            self.w(c, 0x02, (self.filter_mode() & 0xf800) | self.f_param())
        elif k < 0.45:
            self.w(c, 0x10, self.pitch())
            self.w(c, 0x0b, r.randrange(0x80) << 8)
        elif k < 0.55:                                # release (bit 15)
            self.w(c, 0x09, 0x8000 | (r.randrange(0x80) << 8) | r.randrange(0x100))
        elif k < 0.6:
            self.w(c, 0x09, (r.randrange(0x80) << 8) | r.randrange(0x100))
        elif k < 0.65:
            self.w(c, 0x04, r.randrange(0x20) << 11)
        elif k < 0.7:
            self.w(c, 0x0a, self.lfo_tsp())
            self.w(c, 0x05, r.randrange(0x80))
        elif k < 0.75:
            self.w(c, 0x07, self.speed_target())
            self.w(c, 0x08, self.speed_target())
        elif k < 0.8:
            self.mixer_regs(r.randrange(0x20), 0x38 if r.random() < 0.5 else 0x32)
        elif k < 0.84:
            self.w(c, 0x03, (r.randrange(0x80) << 8) | self.level8())
        elif k < 0.9:                                 # reads
            for _ in range(r.randrange(1, 4)):
                cc = r.randrange(64)
                slot = r.choice([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x10, 0x11,
                                 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x20, 0x22, 0x24, 0x26, 0x28, 0x2a,
                                 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d])
                self.rd((cc << 6) | slot)
        elif k < 0.97:                                # internal port: envelope status / pitch EG flag / 6
            port = r.choice([0, 0, 4, 4, 6, 2])
            self.wa(0x04e, (port << 8) | r.randrange(64))
            self.rd(0x04f)
            self.rd(0x04e)
        else:
            co = self.iir_coefs()
            for slot, v in zip((0x24, 0x20, 0x22, 0x2a, 0x28, 0x26), co):
                self.w(c, slot, v)

    def dense(self, wave_words, formats):
        r = self.r
        for i in range(0x20):
            self.mixer_regs(i, 0x38)
        for c in range(64):
            for i, v in enumerate([0x0808, 0x0810, 0x1008, 0xffff, 0xffff, 0xffff]):
                self.w(c, 0x32 + i, v)                # mode 7 on every output, small attenuations
        for i in range(16):
            self.meli(i, r.randrange(-(1 << 26), 1 << 26))
        for c in range(64):
            self.w(c, 0x00, (r.randrange(4) << 14) | (r.randrange(2) << 12) | r.randrange(1, 0x800))
            self.w(c, 0x01, (r.randrange(0x80) << 8) | r.randrange(0x20))
            self.w(c, 0x02, (r.randrange(4) << 14) | (r.randrange(1, 0x10) << 11) | r.randrange(1, 0x800))
            self.w(c, 0x03, (r.randrange(0x80) << 8) | r.randrange(0x20))
            self.w(c, 0x04, r.randrange(0x20) << 11)
            self.w(c, 0x05, r.randrange(0x80))
            self.w(c, 0x06, (0x7f << 8) | 0x00)
            self.w(c, 0x07, (0x40 << 8) | 0x00)
            self.w(c, 0x08, (0x40 << 8) | 0x00)
            self.w(c, 0x09, r.randrange(0x80) << 8)
            self.w(c, 0x0a, self.lfo_tsp())
            self.w(c, 0x0b, 0)
            self.w(c, 0x10, 0)
            self.w(c, 0x11, r.randrange(-0x400, 0x400) & 0x3fff)
            fmt = int(r.choice(formats))
            scale = r.randrange(8) if fmt == 3 else r.choice([0, r.randrange(8)])
            adr = r.randrange(wave_words)
            self.w(c, 0x12, 0)
            self.w(c, 0x13, r.randrange(1, 64))
            self.w(c, 0x14, 0)
            self.w(c, 0x15, r.randrange(4000, 60000))
            self.w(c, 0x16, ((fmt << 30) | (scale << 27) | (r.randrange(4) << 25) | adr) >> 16)
            self.w(c, 0x17, adr)
            for slot, v in zip((0x24, 0x20, 0x22, 0x2a, 0x28, 0x26), self.iir_coefs()):
                self.w(c, slot, v)
        for a in (0x1cf, 0x1ce, 0x18f, 0x18e):
            self.wa(a, 0xffff)
        self.wa(0x20e, 0)
        self.out.append("%d end" % self.total)

    # ---- MEG (--meg)
    def meg_insn(self, pc):
        r = self.r
        o = 0
        def put(lsb, width, v):
            nonlocal o
            o |= (v & ((1 << width) - 1)) << lsb
        if r.random() < 0.04:                       # a conditional skip forward in the block
            put(63, 1, 1)
            cond = r.choice([0x00, 0x08, 0x0c, 0x0a, 0x0e, r.randrange(256)])
            put(0x18, 8, cond)
            put(0x10, 8, min(0xff, (pc & 0xff) + r.randrange(1, 12)) if r.random() < 0.9 else r.randrange(256))
            if r.random() < 0.3:
                put(0x3b, 1, 1); put(0x38, 3, r.randrange(8)); put(0x3c, 1, r.randrange(2))
            return o
        put(0x04, 6, r.randrange(64) if r.random() < 0.5 else r.choice([0x20 + r.randrange(16), 0x30 + r.randrange(4)]))
        put(0x0b, 7, r.randrange(128))
        put(0x0a, 1, r.random() < 0.5)
        put(0x12, 1, r.randrange(2)); put(0x13, 1, r.random() < 0.2)
        put(0x14, 2, r.randrange(4)); put(0x16, 2, r.randrange(4))
        put(0x18, 2, r.randrange(4)); put(0x1a, 2, r.choice([0, 0, 1, 2, 3]))
        put(0x1c, 2, r.choice([0, 0, 0, 1, 2, 3])); put(0x1e, 2, r.choice([0, 0, 1, 2, 3]))
        put(0x20, 1, r.random() < 0.3)
        if pc % 3 == 0 and r.random() < 0.6:
            put(0x24, 2, r.choice([1, 2, 2, 3]))
            put(0x21, 1, r.random() < 0.3); put(0x22, 1, r.random() < 0.15)
            put(0x23, 1, r.random() < 0.08)
        elif r.random() < 0.02:
            put(0x24, 2, r.randrange(4))            # a memory access off the third step
        if r.random() < 0.6:
            put(0x27, 6, r.randrange(64) if r.random() < 0.6 else r.choice([0x20 + r.randrange(16), 0x30 + r.randrange(4)]))
        put(0x2d, 3, r.choice([0, 1, 2, 3, 4, 4, 5, 6, 6, 6, 7]))
        if r.random() < 0.6:
            put(0x30, 7, r.randrange(128))
        put(0x37, 1, r.random() < 0.3)
        put(0x38, 3, r.randrange(8))
        put(0x3b, 1, r.random() < 0.3); put(0x3c, 1, r.randrange(2))
        k = r.random()
        if k < 0.08: put(0x3d, 1, 1)                 # memory write value
        elif k < 0.12: put(0x3e, 1, 1)               # index
        elif k < 0.15: put(0x3d, 2, 3)               # second index
        return o

    def meg_program(self, words=None):
        r = self.r
        start = r.randrange(0x180) if words else 0
        n = words or 0x180
        self.wa(0x40f, start)
        for i in range(n):
            o = self.meg_insn((start + i) % 0x180)
            for sel, a in enumerate((0x44e, 0x44f, 0x48e, 0x48f)):
                self.wa(a, (o >> (48 - 16 * sel)) & 0xffff)

    def meg_consts(self, n):
        r = self.r
        for _ in range(n):
            idx = r.randrange(0x180)
            v = r.randrange(-0x8000, 0x8000) if r.random() < 0.7 else r.randrange(-0x1000, 0x1000)
            self.w(idx // 6, 0x21 + 2 * (idx % 6), v)

    def meg_offsets(self, n):
        r = self.r
        for _ in range(n):
            idx = r.randrange(0x80)
            self.w(idx // 2, 0x30 + (idx & 1), r.randrange(0x10000))

    def meg_lfos(self, n):
        r = self.r
        for _ in range(n):
            i = r.randrange(24)
            self.w(i // 2, 0x3e + (i & 1), r.randrange(0x10000))
        if r.random() < 0.8:
            self.wa(0x40e, 0)

    def meg_map(self):
        r = self.r
        base = 0
        for i in range(8):
            size = r.choice([0, 0, 1, 1, 2, 3, 4])   # 1 K << size words
            if r.random() < 0.15:
                v = r.randrange(0x10000)
            else:
                key = min(31, i * 4 + r.randrange(4))
                v = (key << 11) | (size << 8) | (base & 0xff)
                base += 1 << size
            self.wa(0x60e + 0x40 * i, v)

    def meg_read(self):
        r = self.r
        k = r.random()
        if k < 0.3: self.rd((r.randrange(0x180) // 6) << 6 | (0x21 + 2 * r.randrange(6)))
        elif k < 0.45: self.rd((r.randrange(0x40) << 6) | (0x30 + r.randrange(2)))
        elif k < 0.55: self.rd((r.randrange(12) << 6) | (0x3e + r.randrange(2)))
        else: self.rd(r.choice([0x40f, 0x44e, 0x44f, 0x48e, 0x48f, 0x60e, 0x6ce, 0x7ce, 0x80e, 0x84e, 0x98e, 0x98f]))

    def meg_setup(self):
        self.meg_map()
        self.meg_program()
        self.meg_consts(0x180)
        self.meg_offsets(0x80)
        self.meg_lfos(24)
        for i in range(0x10):                         # MEG returns into the mixer
            self.mixer_regs(i, 0x38)

    def meg_tweak(self):
        r = self.r
        k = r.random()
        if k < 0.25: self.meg_consts(r.randrange(1, 20))
        elif k < 0.4: self.meg_offsets(r.randrange(1, 8))
        elif k < 0.5: self.meg_lfos(r.randrange(1, 4))
        elif k < 0.6: self.meg_program(r.randrange(1, 12))
        elif k < 0.65: self.meg_map()
        elif k < 0.75: self.wa(0x80e, r.randrange(0x100) if r.random() < 0.5 else 0)
        elif k < 0.78: self.wa(0x80f, 1 << r.randrange(8))
        elif k < 0.88:
            self.wa(0x94e, r.randrange(4)); self.wa(0x94f, r.randrange(0x10000))
            if r.random() < 0.5:
                self.wa(0x98e, r.randrange(0x10000)); self.wa(0x98f, r.randrange(0x10000))
            else:
                self.rd(0x98e); self.rd(0x98f)
        else:
            for _ in range(r.randrange(1, 4)):
                self.meg_read()

    def run(self, wave_words, meg=False):
        r = self.r
        # power-on: some mixer routes for the MEG returns and MELI, and every voice once
        for i in range(0x20):
            if r.random() < 0.4:
                self.mixer_regs(i, 0x38)
        for c in range(64):
            if r.random() < 0.6:
                self.mixer_regs(c)
        for i in range(16):
            self.meli(i, r.randrange(-(1 << 26), 1 << 26))
        if meg:
            self.meg_setup()
        while self.n < self.total:
            k = r.random()
            if meg and r.random() < 0.06:
                self.meg_tweak()
            if k < 0.02:
                chans = r.sample(range(64), r.choice([1, 1, 2, 4, 8, 16]))
                self.note_on(chans, wave_words)
            elif k < 0.12:
                self.tweak(wave_words)
            elif k < 0.14:
                self.meli(r.randrange(16), r.randrange(-(1 << 26), 1 << 26) if r.random() < 0.9 else r.randrange(-(1 << 31), 1 << 31))
            self.n += r.choice([1, 1, 2, 5, 20, 60])
        self.out.append("%d end" % self.total)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("seed", type=int)
    ap.add_argument("stim")
    ap.add_argument("wave")
    ap.add_argument("--seconds", type=float, default=0.25)
    ap.add_argument("--wave-mb", type=int, default=4)
    ap.add_argument("--dense")
    ap.add_argument("--meg", action="store_true")
    a = ap.parse_args()
    size = a.wave_mb << 20
    wr = random.Random(a.seed * 7919 + 1)
    with open(a.wave, "wb") as f:
        f.write(wr.randbytes(size))
    g = Gen(a.seed, a.seconds)
    if a.dense:
        g.dense(size // 4, a.dense)
    else:
        g.run(size // 4, a.meg)
    with open(a.stim, "w") as f:
        f.write("\n".join(g.out) + "\n")


if __name__ == "__main__":
    main()
