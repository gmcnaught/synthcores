#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# MU2000 tests that need no ROMs and no reference build (the CI entry point):
#   1. y0: tools/sh2_randprog.py still gives the committed test images (tests/y0/SEED.hex),
#      whose reference traces are hashed in tests/y0/expected.txt (tests/y0_check.sh, local);
#   2. y1: srg320's SH-2 (sim/sh2_bench, Verilator) runs those images and the delay-slot test
#      (tools/sh2_slotpc.py); each trace (state after every instruction, every write, retire and
#      write cycles) hashes to the reference's with the pipeline model, y0trace --pipe
#      (tests/y1/expected.txt, from tests/y1_check.sh, local).
# Needs python3, a C++ compiler and Verilator 5.
# Prints "mu2000 ci: N passed, N failed"; exits 1 on any failure.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
pass=0; failed=0
for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.bin" --extra 100)"
    if python3 -c 'import sys; sys.exit(open(sys.argv[2], "rb").read() != bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin" \
        && grep -q "^$seed $stop " "$here/y0/expected.txt"; then
        pass=$((pass + 1)); echo "== y0 image $seed: PASS"
    else
        failed=$((failed + 1)); echo "== y0 image $seed: FAIL"
    fi
done
bench="$("$core/sim/build_sh2_bench.sh" 2>"$work/build.log")" || { cat "$work/build.log"; bench=; }
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
y1() {   # NAME IMAGE STOP
    local line
    [ -n "$bench" ] || return 1
    "$bench" "$2" 1000000 --stop-pc "$3" > "$work/$1.hdl" || return 1
    line="$1 $3 $(grep -c '^I' "$work/$1.hdl") $(grep -c '^W' "$work/$1.hdl") $(sha < "$work/$1.hdl")"
    grep -qx "$line" "$here/y1/expected.txt" || { echo "  $line not in tests/y1/expected.txt"; return 1; }
}
for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.bin" --extra 100)"
    if y1 "$seed" "$work/$seed.bin" "$stop"; then pass=$((pass + 1)); echo "== y1 SH-2 $seed: PASS"
    else failed=$((failed + 1)); echo "== y1 SH-2 $seed: FAIL"; fi
done
stop="$(python3 "$core/tools/sh2_slotpc.py" "$work/slot.bin")"
if y1 slot "$work/slot.bin" "$stop"; then pass=$((pass + 1)); echo "== y1 SH-2 slot: PASS"
else failed=$((failed + 1)); echo "== y1 SH-2 slot: FAIL"; fi
echo "mu2000 ci: $pass passed, $failed failed"
[ "$failed" = 0 ]
