#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# MU2000 tests that need no ROMs (the CI entry point; runs from any directory):
#   y0: tools/sh2_randprog.py still gives the committed test images (tests/y0/SEED.hex), whose
#       reference traces are hashed in tests/y0/expected.txt (tests/y0_check.sh, local).
#   y3: the SWP30 HDL (hdl/swp30: AWM2, mixer, MEG) on seeded stimuli (tools/swp30_stimgen.py,
#       random wave memory; with the option meg, random MEG programs too) is identical to the
#       reference (ref/swp30, S-MU2000's model) sample by sample, with every voice record and the
#       MEG's state checked after every sample. tests/y3/expected.txt pins each stimulus's hash
#       and the reference's output hash, so a change in the generator or the reference shows as
#       such; its fifth column sets the options (meg, rlat=N and rbusy for the reverb RAM).
#   y1: srg320's SH-2 (sim/sh2_bench, Verilator) runs the y0 images and the delay-slot test
#       (tools/sh2_slotpc.py); each trace (state after every instruction, every write, retire and
#       write cycles) hashes to the reference's with the pipeline model, y0trace --pipe
#       (tests/y1/expected.txt, from tests/y1_check.sh, local).
# Needs cmake, python3, a C++20 compiler, Verilator 5; ninja optional.
# Prints "mu2000 ci: N passed, N failed"; exits 1 on any failure.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
out="${MU2000_SIM_OUT:-$core/out/sim}"
jobs="${MU2000_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
gen=()
command -v ninja >/dev/null && gen=(-G Ninja)
command -v ccache >/dev/null && gen+=(-DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
py=python3; command -v pypy3 >/dev/null && py=pypy3

pass=0; failed=0
step() {   # NAME COMMAND...
    local name=$1; shift
    if "$@"; then pass=$((pass + 1)); echo "== $name: PASS"
    else failed=$((failed + 1)); echo "== $name: FAIL"; fi
}

y0() {
    local work ok=0 hex seed stop
    work="$(mktemp -d)"
    for hex in "$here"/y0/*.hex; do
        seed="$(basename "$hex" .hex)"
        stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.bin" --extra 100)"
        if python3 -c 'import sys; sys.exit(open(sys.argv[2], "rb").read() != bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin" \
            && grep -q "^$seed $stop " "$here/y0/expected.txt"; then
            echo "y0 image $seed: identical"
        else
            echo "y0 image $seed: differs"; ok=1
        fi
    done
    rm -rf "$work"
    return $ok
}

y1() {
    local work bench ok=0 hex seed stop
    work="$(mktemp -d)"
    bench="$("$core/sim/build_sh2_bench.sh" 2>"$work/build.log")" || { cat "$work/build.log"; rm -rf "$work"; return 1; }
    y1_one() {   # NAME IMAGE STOP
        local line
        "$bench" "$2" 1000000 --stop-pc "$3" > "$work/$1.hdl" || return 1
        line="$1 $3 $(grep -c '^I' "$work/$1.hdl") $(grep -c '^W' "$work/$1.hdl") $(sha < "$work/$1.hdl")"
        grep -qx "$line" "$here/y1/expected.txt" || { echo "  $line not in tests/y1/expected.txt"; return 1; }
    }
    for hex in "$here"/y0/*.hex; do
        seed="$(basename "$hex" .hex)"
        stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.bin" --extra 100)"
        if y1_one "$seed" "$work/$seed.bin" "$stop"; then echo "y1 SH-2 $seed: identical"
        else echo "y1 SH-2 $seed: differs"; ok=1; fi
    done
    stop="$(python3 "$core/tools/sh2_slotpc.py" "$work/slot.bin")"
    if y1_one slot "$work/slot.bin" "$stop"; then echo "y1 SH-2 slot: identical"
    else echo "y1 SH-2 slot: differs"; ok=1; fi
    rm -rf "$work"
    return $ok
}

# RECORD=1 rewrites tests/y3/expected.txt from this run (after checking the HDL)
y3() {
    local d="$out/y3ci" ok=0 seed secs want_stim want_ref opts got_stim got_ref o
    local rec=() gargs=() bargs=()
    mkdir -p "$d"
    while read -r seed secs want_stim want_ref opts; do
        [ -z "$seed" ] || [ "${seed:0:1}" = "#" ] && continue
        # options (fifth column, comma-separated): meg (program the MEG), rlat=N, rbusy (reverb RAM)
        gargs=(); bargs=()
        for o in ${opts//,/ }; do
            case $o in
                meg) gargs+=(--meg) ;;
                rlat=*) bargs+=(--rlat "${o#rlat=}") ;;
                rbusy) bargs+=(--rbusy) ;;
            esac
        done
        "$py" "$core/tools/swp30_stimgen.py" "$seed" "$d/$seed.txt" "$d/$seed.wave" --seconds "$secs" ${gargs[@]+"${gargs[@]}"}
        got_stim=$(cat "$d/$seed.txt" "$d/$seed.wave" | sha)
        "$out/swp30_replay" "$d/$seed.wave" "$d/$seed.txt" "$d/$seed.raw" > /dev/null
        got_ref=$(sha < "$d/$seed.raw")
        rec+=("$seed $secs $got_stim $got_ref${opts:+ $opts}")
        if ! "$out/swp30_bench" "$d/$seed.wave" "$d/$seed.txt" --vcheck --quiet ${bargs[@]+"${bargs[@]}"} > "$d/$seed.out" 2>&1; then
            echo "y3 seed $seed: HDL differs from the reference: $(tail -1 "$d/$seed.out")"; ok=1; continue
        fi
        if [ "${RECORD:-0}" != 1 ] && [ "$got_stim" != "$want_stim" ]; then
            echo "y3 seed $seed: the stimulus changed ($got_stim)"; ok=1; continue
        fi
        if [ "${RECORD:-0}" != 1 ] && [ "$got_ref" != "$want_ref" ]; then
            echo "y3 seed $seed: the reference's output changed ($got_ref)"; ok=1; continue
        fi
        echo "y3 seed $seed: identical ($(head -1 "$d/$seed.out"))"
    done < "$here/y3/expected.txt"
    if [ "${RECORD:-0}" = 1 ] && [ "$ok" = 0 ]; then
        { grep '^#' "$here/y3/expected.txt"; printf '%s\n' "${rec[@]}"; } > "$d/expected.txt"
        cp "$d/expected.txt" "$here/y3/expected.txt"
    fi
    return $ok
}

step y0 y0
step y1 y1
if cmake -Wno-dev -S "$core/sim" -B "$out" "${gen[@]}" -DCMAKE_BUILD_TYPE=Release >/dev/null &&
   cmake --build "$out" -j "$jobs" --target swp30_bench swp30_replay >/dev/null; then
    step y3 y3
else
    failed=$((failed + 1)); echo "== y3: FAIL (swp30_bench did not build)"
fi
echo "mu2000 ci: $pass passed, $failed failed"
[ "$failed" = 0 ]
