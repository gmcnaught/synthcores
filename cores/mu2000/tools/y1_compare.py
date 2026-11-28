#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Compare two SH-2 traces in y0trace's format (reference vs the Y1 HDL bench).

  y1_compare.py REF HDL [--cycles] [--max N]

Without --cycles the last field of I lines and the cycle field of W lines are ignored
(semantics only). Prints the first N differences with the instruction before each, and a
summary line "y1 compare: <n> I lines, <n> W lines, <n> differences".
"""
import argparse
import sys

NAMES = ["R%d" % i for i in range(16)] + ["SR", "GBR", "VBR", "PR", "MACH", "MACL", "cycle"]


def load(path, cycles):
    out = []
    with open(path) as f:
        for line in f:
            p = line.split()
            if not p:
                continue
            if p[0] == "I":
                out.append(("I", p[1], p[2], tuple(p[3:] if cycles else p[3:-1])))
            elif p[0] == "W":
                out.append(("W", None, None, tuple(p[2:] if not cycles else p[1:])))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ref")
    ap.add_argument("hdl")
    ap.add_argument("--cycles", action="store_true")
    ap.add_argument("--max", type=int, default=5)
    a = ap.parse_args()
    r, h = load(a.ref, a.cycles), load(a.hdl, a.cycles)
    diffs = 0
    prev = None
    for i in range(max(len(r), len(h))):
        x = r[i] if i < len(r) else None
        y = h[i] if i < len(h) else None
        if x != y:
            diffs += 1
            if diffs <= a.max:
                print("difference at record %d (after %s)" % (i, prev))
                print("  ref: %s" % (x,))
                print("  hdl: %s" % (y,))
                if x and y and x[0] == y[0] == "I" and x[1:3] == y[1:3]:
                    fields = [NAMES[k] for k in range(len(x[3])) if x[3][k] != y[3][k]]
                    print("  fields: %s" % ", ".join(fields))
            if x is None or y is None or x[0] != y[0] or x[1] != y[1]:
                break       # out of step: stop counting
        if x and x[0] == "I":
            prev = "%s %s" % (x[1], x[2])
    ni = sum(1 for x in r if x[0] == "I")
    nw = sum(1 for x in r if x[0] == "W")
    print("y1 compare: %d I lines, %d W lines, %d differences" % (ni, nw, diffs))
    sys.exit(1 if diffs else 0)


if __name__ == "__main__":
    main()
