#!/usr/bin/env pypy3
# SPDX-License-Identifier: MIT
"""Cache hit rates for the MU2000 CPU's memory requests (Y4/Y5 memory planning).

Reads the request log of sim/mu2000_cpu_bench --memlog (5 bytes a request: the address as a
little-endian u32; kind: bit 0 a write, bits 1-3 the size, bits 4-5 the area: 0 program ROM,
1 work RAM, 2 DRAM, 3 SWP30 or other) and runs set-associative LRU caches over it, one per area
(ROM, work RAM, DRAM), for each line size and capacity given. Writes are write-through with
allocation (they update a resident line and count as hits when it is resident), as a cache in
front of DDR3 would keep RAM coherent. Prints the request mix and, per area and configuration,
the hit rate and the misses per 1,000 requests.

Run it under pypy3 (plain Python: dictionaries and lists, no NumPy):
    pypy3 tools/mu2000_cache_sim.py out/y4/piano.memlog [--lines 16,32,64] [--sizes 1,2,4,8,16,32] [--ways 1,2,4]
Sizes are KB.
"""
import argparse
import sys

AREAS = ("ROM", "work RAM", "DRAM", "SWP30/other")


class Cache:
    """Set-associative LRU: per set a list of tags, most recent last."""

    def __init__(self, size_kb, line, ways):
        self.line_shift = line.bit_length() - 1
        nsets = (size_kb * 1024) // (line * ways)
        self.set_mask = nsets - 1
        self.set_shift = nsets.bit_length() - 1
        self.ways = ways
        self.sets = [[] for _ in range(nsets)]
        self.hits = 0
        self.misses = 0

    def access(self, addr, write):
        ln = addr >> self.line_shift
        s = self.sets[ln & self.set_mask]
        tag = ln >> self.set_shift
        if tag in s:
            if s[-1] != tag:
                s.remove(tag)
                s.append(tag)
            self.hits += 1
            return
        self.misses += 1
        s.append(tag)
        if len(s) > self.ways:
            del s[0]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("log")
    ap.add_argument("--lines", default="16,32,64")
    ap.add_argument("--sizes", default="1,2,4,8,16,32")
    ap.add_argument("--ways", default="1,2,4")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many requests (0: all)")
    a = ap.parse_args()
    lines = [int(x) for x in a.lines.split(",")]
    sizes = [int(x) for x in a.sizes.split(",")]
    ways = [int(x) for x in a.ways.split(",")]

    caches = {area: [] for area in range(3)}
    for area in range(3):
        for ln in lines:
            for kb in sizes:
                for w in ways:
                    if kb * 1024 >= ln * w:
                        caches[area].append(((ln, kb, w), Cache(kb, ln, w)))

    count = [[0, 0] for _ in range(4)]          # [reads, writes] by area
    n = 0
    with open(a.log, "rb") as f:
        while True:
            buf = f.read(5 << 16)
            if not buf:
                break
            for i in range(0, len(buf) - 4, 5):
                addr = buf[i] | buf[i + 1] << 8 | buf[i + 2] << 16 | buf[i + 3] << 24
                kind = buf[i + 4]
                wr = kind & 1
                area = kind >> 4
                count[area][wr] += 1
                if area < 3:
                    for _, c in caches[area]:
                        c.access(addr, wr)
                n += 1
            if a.limit and n >= a.limit:
                break

    print(f"{n} requests")
    for area in range(4):
        r, w = count[area]
        if r or w:
            print(f"  {AREAS[area]:12s} reads {r:11d}  writes {w:10d}  ({100.0 * (r + w) / max(n, 1):5.1f}%)")
    for area in range(3):
        if not sum(count[area]):
            continue
        print(f"\n{AREAS[area]}: line bytes, KB, ways -> hit rate, misses per 1,000 of all requests")
        for (ln, kb, w), c in caches[area]:
            tot = c.hits + c.misses
            print(f"  {ln:3d} B {kb:3d} KB {w}-way  {100.0 * c.hits / max(tot, 1):7.3f}%  {1000.0 * c.misses / max(n, 1):8.3f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
