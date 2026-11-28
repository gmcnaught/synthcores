#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""CI (no ROMs): MIDI in (hdl/p2k_midi.sv) in front of UART1 (cores/proteus/p2k/rtl/cpu/mcf5206e_periph.sv),
sim/midi_bench.sv + sim/midi_tb.cpp. 400 bytes back to back while the CPU stops reading for 60 ms:
with p2k_midi holding bytes while the UART's 3-character FIFO is full, every byte arrives in order
with no overrun; with the line straight into the UART (bypass), bytes must be lost, so the test can
tell the two apart."""
import os
import subprocess
import unittest

from p2k_vlt import LINT_VLT  # tests/ is sys.path[0]

CORE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.dirname(os.path.dirname(CORE))
OUT = os.path.join(CORE, "build", "midi_tb")


class MidiTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.makedirs(OUT, exist_ok=True)
        subprocess.run(["verilator", "--cc",
                        os.path.join(ROOT, "modules", "synthframe", "hdl", "midi", "synthframe_midi_rx.sv"),
                        os.path.join(CORE, "hdl", "p2k_midi.sv"),
                        os.path.join(ROOT, "cores", "proteus", "p2k", "rtl", "cpu", "mcf5206e_periph.sv"),
                        os.path.join(CORE, "sim", "midi_bench.sv"),
                        "--top-module", "midi_bench",
                        "--exe", os.path.join(CORE, "sim", "midi_tb.cpp"), "-Mdir", os.path.join(OUT, "obj"),
                        "-O3", "-CFLAGS", "-O2 -std=c++17", "-Wno-style", *LINT_VLT,
                        "--build", "-j", os.environ.get("VERILATOR_JOBS", "4"), "-o", os.path.join(OUT, "midi_tb")],
                       check=True, stdout=subprocess.DEVNULL)

    def run_tb(self, *args):
        r = subprocess.run([os.path.join(OUT, "midi_tb"), *args], stderr=subprocess.PIPE, text=True)
        print(r.stderr.strip())
        return r.returncode

    def test_no_loss_with_hold(self):
        self.assertEqual(self.run_tb(), 0)

    def test_bypass_loses_bytes(self):
        self.assertNotEqual(self.run_tb("bypass"), 0)


if __name__ == "__main__":
    unittest.main()
