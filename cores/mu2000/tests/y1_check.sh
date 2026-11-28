#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# MU2000 Y1 checks (local: builds the patched S-MU2000 with ref/build.sh, srg320's decoder table
# with tools/sh2_decode/build.sh and the HDL bench with sim/build_sh2_bench.sh; needs git, make,
# a C++20 compiler and Verilator 5):
#   1. semantics: the reference (y0trace) and srg320's SH-2 (sim/sh2_bench) give identical
#      traces, cycle fields aside: every instruction's PC, opcode, R0-R15, SR, GBR, VBR, PR,
#      MACH, MACL, and every write;
#   2. timing: the reference timed by the pipeline model (y0trace --pipe) and the HDL give
#      identical traces including the cycle fields (retire cycle of each instruction, cycle of
#      each write; zero wait states);
# on tests/y0/*.hex (seeds 1-4), the delay-slot test (tools/sh2_slotpc.py) and N more random
# seeds (tools/sh2_randprog.py --extra 300 --div1-distinct, seeds 5..N+4; default N = 200).
# The --pipe traces of the committed images and the slot test are hashed in
# tests/y1/expected.txt, which tests/ci.sh checks the HDL against.
#   y1_check.sh [N] [--update]
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
n=200; update=0
for a in "$@"; do case "$a" in --update) update=1 ;; *) n=$a ;; esac; done
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
ref="$("$core/ref/build.sh")"
y0=""   # the interpreter build's y0trace (build/ or build-linux/ ...), not build-cosim/
for d in "$ref"/build*; do [ "$d" != "$ref/build-cosim" ] && [ -x "$d/y0trace" ] && { y0="$d/y0trace"; break; }; done
table="$("$core/tools/sh2_decode/build.sh")"
bench="$("$core/sim/build_sh2_bench.sh")"
work="$core/out/y1check"; rm -rf "$work"; mkdir -p "$work"
exp="$here/y1/expected.txt"
fail=0; new=("# name stop_pc instructions writes sha256: y0trace --pipe (= the HDL bench) to the stop PC (tests/y1_check.sh)")

one() {   # NAME IMAGE STOP [record]
    local name=$1 img=$2 stop=$3 rec=${4:-}
    "$y0" "$img" 1000000 --stop-pc "$stop" > "$work/$name.ref"
    "$y0" "$img" 1000000 --stop-pc "$stop" --pipe "$table" > "$work/$name.pipe"
    "$bench" "$img" 1000000 --stop-pc "$stop" > "$work/$name.hdl" 2> "$work/$name.err" || { echo "$name: bench failed"; cat "$work/$name.err"; return 1; }
    python3 "$core/tools/y1_compare.py" "$work/$name.ref" "$work/$name.hdl" > "$work/$name.sem" || { echo "$name: semantics"; head -8 "$work/$name.sem"; return 1; }
    python3 "$core/tools/y1_compare.py" --cycles "$work/$name.pipe" "$work/$name.hdl" > "$work/$name.cyc" || { echo "$name: timing"; head -8 "$work/$name.cyc"; return 1; }
    if [ -n "$rec" ]; then
        local line="$name $stop $(grep -c '^I' "$work/$name.pipe") $(grep -c '^W' "$work/$name.pipe") $(sha < "$work/$name.pipe")"
        new+=("$line")
        if [ $update = 0 ] && ! grep -qx "$line" "$exp"; then echo "$name: $line not in expected.txt"; return 1; fi
    fi
}

for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    python3 -c 'import sys; open(sys.argv[2], "wb").write(bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin"
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" /dev/null --extra 100)"
    one "$seed" "$work/$seed.bin" "$stop" record || fail=1
done
stop="$(python3 "$core/tools/sh2_slotpc.py" "$work/slot.bin")"
one slot "$work/slot.bin" "$stop" record || fail=1
ok=0
for s in $(seq 5 $((n + 4))); do
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$s" "$work/r$s.bin" --extra 300 --div1-distinct)"
    if one "r$s" "$work/r$s.bin" "$stop"; then ok=$((ok + 1)); else fail=1; fi
    rm -f "$work/r$s".*
done
echo "random seeds 5-$((n + 4)): $ok of $n identical (semantics and cycles)"
if [ $update = 1 ]; then printf '%s\n' "${new[@]}" > "$exp"; echo "wrote $exp"; fi
[ $fail = 0 ] && echo "y1: PASS" || { echo "y1: FAIL"; exit 1; }
