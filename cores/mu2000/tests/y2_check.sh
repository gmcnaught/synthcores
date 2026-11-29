#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# MU2000 Y2 reference checks (local: builds the patched S-MU2000 and the co-simulation with
# ref/build.sh, so needs git, make, a C++20 compiler and Verilator 5):
#   1. the co-simulation (srg320's SH_core in S-MU2000 with the SH7043 bus-timing model,
#      MU2000_COSIM=1) writes the same (size, address, data) sequence as the interpreter on the
#      committed Y0 images and on N generated programs (tools/sh2_randprog.py, --extra 300
#      --div1-distinct), with the BSC's reset waits (15 per CS access), and the lockstep check
#      (MU2000_COSIM_CHECK=1: S-MU2000's interpreter shadows the core, fed the core's read values,
#      and compares writes and R0-R15/PR/SR/GBR/VBR after every retired instruction) finds no
#      mismatch;
#   2. the peripheral HDL (hdl/sh2: CMT, INTC, MTU ch 0/1/3, SCI0/1, the A/D pair, ports A/E +
#      PFC, BSC; hdl/mu2000_board_io.sv, hdl/mu2000_sci4.sv) beside S-MU2000's peripherals and board
#      (MU2000_COSIM_PERIPH=1) on N random programs that drive them (tools/sh7043_periph_prog.py,
#      1,500 operations each, 2 M cycles; MU2000_SCI_LOOP=1: each SCI's transmit line drives the
#      other's receive line), with the HDL scheduler making the catch-ups (MU2000_COSIM_SCHED=1):
#      every read value, interrupt raise, SCI transmit line, port register, bus cost, LCD bus read,
#      SCI4 IRQ line and the event time equal;
#   3. --firmware, with MU2000_ROM_DIR: the v2.01 firmware boots under the co-simulation to MIDI
#      reception and plays S-MU2000's `piano` case for 1 s under the lockstep check and the
#      peripheral HDL check (MU2000_COSIM_PERIPH=1 and MU2000_COSIM_SCHED=1: all the units above
#      and the scheduler) (about 6 minutes): no mismatch; prints the boot time and the counters.
#   y2_check.sh [N] [--firmware]       N generated programs (default 40, seeds 100..)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
n=40; fw=0
for a in "$@"; do case "$a" in --firmware) fw=1 ;; *) n="$a" ;; esac; done
ref="$("$core/ref/build.sh")"
bin=""   # the interpreter build (build/ or build-linux/ ...), not build-cosim/
for d in "$ref"/build*; do [ "$d" != "$ref/build-cosim" ] && [ -x "$d/y0trace" ] && { bin="$d"; break; }; done
cbin="$ref/build-cosim"
[ -x "$cbin/y0trace" ] || { echo "no co-simulation build (Verilator missing?)"; exit 1; }
work="$core/out/y2check"; mkdir -p "$work"
fail=0; ok=0
check() {   # image stop_pc label
    "$bin/y0trace" "$1" 1000000 --stop-pc "$2" > "$work/i.trace"
    MU2000_COSIM=1 MU2000_COSIM_CHECK=1 MU2000_COSIM_STATS=1 MU2000_COSIM_CYCLES=400000 \
        "$cbin/y0trace" "$1" 1000000 > "$work/c.trace" 2> "$work/c.err"
    if [ "$(grep '^W' "$work/i.trace" | cut -d' ' -f3-)" = "$(grep '^W' "$work/c.trace" | cut -d' ' -f3-)" ] &&
       [ "$(grep -c '^W' "$work/i.trace")" -gt 0 ] && grep -q ', 0 mismatches$' "$work/c.err"; then
        ok=$((ok + 1))
    else
        echo "$3: the co-simulation differs from the interpreter"; grep 'cosim check' "$work/c.err" | head -3; fail=1
    fi
}
for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    python3 -c 'import sys; open(sys.argv[2], "wb").write(bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin"
    check "$work/$seed.bin" "$(grep "^$seed " "$here/y0/expected.txt" | cut -d' ' -f2)" "image $seed"
done
for seed in $(seq 100 $((99 + n))); do
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/g.bin" --extra 300 --div1-distinct)"
    check "$work/g.bin" "$stop" "seed $seed"
done
echo "co-simulation identical to the interpreter (writes, and state after every instruction): $ok programs"
pok=0
for seed in $(seq 1 "$n"); do
    python3 "$core/tools/sh7043_periph_prog.py" "$seed" "$work/p.bin" --ops 1500 > /dev/null
    MU2000_SCI_LOOP=1 MU2000_COSIM_SCHED=1 MU2000_COSIM_HWINT=1 MU2000_COSIM=1 MU2000_COSIM_PERIPH=1 MU2000_COSIM_STATS=1 MU2000_COSIM_CYCLES=2000000 \
        "$cbin/y0trace" "$work/p.bin" 1000000 > /dev/null 2> "$work/p.err"
    if grep -q '^periph check: [0-9].*, 0 mismatches$' "$work/p.err"; then
        pok=$((pok + 1))
    else
        echo "peripheral program $seed:"; grep 'periph check' "$work/p.err" | head -3; fail=1
    fi
done
echo "peripheral HDL identical to the reference's peripherals: $pok programs"
if [ $fw = 1 ]; then
    : "${MU2000_ROM_DIR:?set MU2000_ROM_DIR (the S-MU2000 ROM layout)}"
    python3 "$ref/tools/make_test_midi.py" "$work/midi" > /dev/null
    MU2000_COSIM=1 MU2000_COSIM_CHECK=1 MU2000_COSIM_PERIPH=1 MU2000_COSIM_SCHED=1 MU2000_COSIM_HWINT=1 MU2000_COSIM_STATS=1 SMU2000_SH2_JIT=0 SMU2000_MEG_JIT=0 \
        "$cbin/render" "$MU2000_ROM_DIR" "$work/midi/piano.mid" "$work/piano.wav" 1.000 --single > "$work/fw.out" 2>&1
    grep -E 'Booted|^cosim' "$work/fw.out" || { echo "firmware did not boot"; fail=1; }
    grep -E '^(cosim|periph) check' "$work/fw.out"
    grep -q '^cosim check: .*, 0 mismatches$' "$work/fw.out" || { echo "firmware: lockstep mismatches"; fail=1; }
    grep -q '^periph check: .*, 0 mismatches$' "$work/fw.out" || { echo "firmware: peripheral HDL mismatches"; fail=1; }
fi
if [ $fail = 0 ]; then echo "y2_check: PASS"; else echo "y2_check: FAIL"; exit 1; fi
