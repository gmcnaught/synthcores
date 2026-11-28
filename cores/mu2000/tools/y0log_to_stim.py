#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Split a Y0 firmware log (MU2000_Y0_LOG, ref/patches/0001) into one SWP30 stimulus per chip.

Usage: y0log_to_stim.py LOG OUT_PREFIX

Writes OUT_PREFIX.master.txt and OUT_PREFIX.slave.txt in tools/swp30_stimgen.py's format, and
OUT_PREFIX.expect.txt with each sample's logged outputs:
    <sample> <master L> <master R> <slave L> <slave R> | slave melo 0-13 | master melo 0-5,8,9
(the O lines). Each chip's stimulus holds its register accesses at the sample the CPU made them
(an access logged at sample index n acts once n samples exist, as the reference's CPU runs before
each sample) and its MELI inputs: the other chip's MELO of the previous sample, as S-MU2000's
mu2000::run_sample wires them (slave outputs 0-13 to master inputs 0-13; master outputs 0-5, 8, 9
to the same slave inputs; slave inputs 6 and 7, the A/D input, stay 0). A MELI line is written
only when the value changes.
"""
import sys

TO_SLAVE = (0, 1, 2, 3, 4, 5, 8, 9)


def main():
    log, pre = sys.argv[1], sys.argv[2]
    out = {"M": open(pre + ".master.txt", "w"), "S": open(pre + ".slave.txt", "w")}
    exp = open(pre + ".expect.txt", "w")
    meli = {"M": [0] * 16, "S": [0] * 16}
    n_samples = 0
    with open(log) as f:
        for line in f:
            if line.startswith("S "):
                _, chip, rw, reg, val, smp, _cyc = line.split()
                if rw == "W":
                    out[chip].write("%s w %03x %s\n" % (smp, int(reg, 16), val))
                else:
                    out[chip].write("%s r %03x\n" % (smp, int(reg, 16)))
            elif line.startswith("O "):
                head, slave_melo, master_melo = line.split("|")
                k = int(head.split()[1])
                exp.write(line)
                n_samples = k + 1
                sm = [int(x) for x in slave_melo.split()]
                mm = [int(x) for x in master_melo.split()]
                for i, v in enumerate(sm):
                    if meli["M"][i] != v:
                        meli["M"][i] = v
                        out["M"].write("%d m %d %08x\n" % (k + 1, i, v & 0xffffffff))
                for i, v in zip(TO_SLAVE, mm):
                    if meli["S"][i] != v:
                        meli["S"][i] = v
                        out["S"].write("%d m %d %08x\n" % (k + 1, i, v & 0xffffffff))
    for c in out:
        out[c].write("%d end\n" % n_samples)
        out[c].close()
    exp.close()
    print("%d samples" % n_samples)


if __name__ == "__main__":
    main()
