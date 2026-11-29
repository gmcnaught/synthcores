#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# MU2000 Y3, local (needs the ROMs): both SWP30 chips on one HDL datapath (hdl/swp30/swp30.sv,
# NCHIP = 2) against the firmware's own register streams, both chips at once.
#   tests/y3_pair_check.sh [--rlat N] [--rgap N] [CASE...]     default cases: spill dense
# (--rgap N: each reverb RAM port takes a request every N clocks; DDR3's is 2)
# spill: 16 parts each holding a six-note chord (96 notes: voices on the slave chip), written
# here; the others are S-MU2000's MIDI cases (tools/make_test_midi.py). The patched reference
# (ref/build.sh, without the co-simulation) renders each with the Y0 log (--boot 8, quiet-region
# skipping and both JITs off), tools/y0log_to_stim.py splits the log, and sim/swp30_pair_bench
# runs the pair with the real wave ROM and sine table and checks both chips' DAC pairs and MELO on
# every sample. MU2000_ROM_DIR is the S-MU2000 ROM directory. Work files go to
# $MU2000_SIM_OUT/y3pair (default out/sim/y3pair); nothing ROM-derived is written elsewhere.
# Prints one line per case; exits 1 on any difference.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
roms="${MU2000_ROM_DIR:?set MU2000_ROM_DIR to the S-MU2000 ROM directory}"
out="${MU2000_SIM_OUT:-$core/out/sim}"
w="$out/y3pair"
mkdir -p "$w/midi"
rlat=12
rgap=1
if [ "${1:-}" = --rlat ]; then rlat=$2; shift 2; fi
if [ "${1:-}" = --rgap ]; then rgap=$2; shift 2; fi
cases=("$@")
[ ${#cases[@]} -gt 0 ] || cases=(spill dense)

ref="$(MU2000_NO_COSIM=1 "$core/ref/build.sh" | tail -1)"
cmake -Wno-dev -S "$core/sim" -B "$out" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$out" --target swp30_pair_bench >/dev/null
python3 -I "$ref/tools/make_test_midi.py" "$w/midi" > "$w/midi/list.txt"
# spill: program changes, then six notes on each of the 16 channels, held 2.5 s (format 0 SMF)
python3 - "$w/midi/spill.mid" <<'EOF'
import struct, sys
ev = []
def var(n):
    b = [n & 0x7f]
    n >>= 7
    while n:
        b.insert(0, 0x80 | (n & 0x7f)); n >>= 7
    return bytes(b)
for ch in range(16):
    ev.append((0, bytes([0xc0 | ch, (ch * 7) % 128])))
for ch in range(16):
    for k, d in enumerate((0, 4, 7, 12, 16, 19)):
        ev.append((10, bytes([0x90 | ch, 36 + ch * 2 + d, 100])))
for ch in range(16):
    for d in (0, 4, 7, 12, 16, 19):
        ev.append((2400, bytes([0x80 | ch, 36 + ch * 2 + d, 0])))
ev.sort(key=lambda e: e[0])
trk, t = b"", 0
for tick, e in ev:
    trk += var(tick - t) + e; t = tick
trk += var(0) + b"\xff\x2f\x00"
open(sys.argv[1], "wb").write(b"MThd" + struct.pack(">IHHH", 6, 0, 1, 480) + b"MTrk" + struct.pack(">I", len(trk)) + trk)
EOF
echo "spill 0 3.0" >> "$w/midi/list.txt"
# the 32 MB wave memory as the SWP30 sees it (S-MU2000's mu2000::load_wave_data)
[ -f "$w/wave32.bin" ] || python3 - "$roms/dump" "$w/wave32.bin" <<'EOF'
import sys
d, o = sys.argv[1], sys.argv[2]
rom = bytearray(0x2000000)
for i, n in enumerate(("xv364a0.ic49", "xv365a0.ic50", "xw848a0.ic53", "xw849a0.ic54")):
    p = open(d + "/" + n, "rb").read()
    assert len(p) == 0x800000, n
    base = 0x1000000 if i >= 2 else 0
    off = 2 if i & 1 else 0
    for j in range(0, len(p), 2):
        rom[base + j * 2 + off:base + j * 2 + off + 2] = p[j:j + 2]
open(o, "wb").write(rom)
EOF

fail=0
for c in "${cases[@]}"; do
    secs=$(awk -v c="$c" '$1 == c { print $3 }' "$w/midi/list.txt" | tail -1)
    if [ ! -f "$w/$c.expect.txt" ]; then
        SMU2000_MEG_SKIP=0 SMU2000_SH2_JIT=0 SMU2000_MEG_JIT=0 MU2000_Y0_LOG="$w/$c.log" \
            "$ref/build/render" "$roms" "$w/midi/$c.mid" "$w/$c.wav" "$secs" --boot 8.000 --single > "$w/$c.render.txt" 2>&1
        python3 "$core/tools/y0log_to_stim.py" "$w/$c.log" "$w/$c" > /dev/null
        rm -f "$w/$c.log"
    fi
    if r=$("$out/swp30_pair_bench" "$w/wave32.bin" "$w/$c" --sintab "$roms/standin/sin-table.bin" --rlat "$rlat" --rgap "$rgap" 2>&1); then
        echo "y3pair $c: $(tail -2 <<< "$r" | tr '\n' ' ')"
    else
        echo "y3pair $c: DIFFERENT: $(tail -3 <<< "$r" | tr '\n' ' ')"; fail=1
    fi
done
exit $fail
