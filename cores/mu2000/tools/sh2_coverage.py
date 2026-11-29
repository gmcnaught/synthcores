#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Firmware instruction coverage for CPU trimming (cores/mu2000/docs/plan.md, cut rules).

Usage:
  sh2_coverage.py REF COUNTS...    REF: the patched reference tree (ref/build.sh prints it);
                                   COUNTS: files written by MU2000_COSIM_COVERAGE ("opcode count")

Classifies every retired opcode with the reference's own decoder (sh2_randprog.ref_decoder) and
prints a Markdown table: each handler with its retired count summed over the runs, then the
handlers the firmware never retired.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from sh2_randprog import ref_decoder  # noqa: E402


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    dec = ref_decoder(sys.argv[1])
    names = sorted({dec(op) for op in range(0x10000)} - {"ILLEGAL"})
    seen = {}
    total = 0
    for f in sys.argv[2:]:
        for line in Path(f).read_text().split("\n"):
            if not line.strip():
                continue
            op, n = line.split()
            h = dec(int(op, 16))
            seen[h] = seen.get(h, 0) + int(n)
            total += int(n)
    print("| Handler | Retired |")
    print("|---|---|")
    for h in sorted(seen, key=lambda k: -seen[k]):
        print("| %s | %d |" % (h, seen[h]))
    missing = [h for h in names if h not in seen]
    print()
    print("%d instructions; %d of %d handlers retired; never retired: %s" % (
        total, len(set(seen) & set(names)), len(names), ", ".join(missing) or "none"))


if __name__ == "__main__":
    main()
