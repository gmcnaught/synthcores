#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# MU2000 Y3, local (needs the ROMs): the SWP30 HDL on the firmware's own register streams.
#   tests/y3_fw_check.sh [CASE...]        default: effects fxchange lofi drumrev dense
# For each of S-MU2000's MIDI cases (tools/make_test_midi.py), the patched reference (ref/build.sh)
# renders it with the Y0 log (--boot 8, quiet-region skipping and both JITs off), the log is split
# into one stimulus per chip (tools/y0log_to_stim.py), and sim/swp30_bench runs each chip against
# the reference with the real wave ROM and sine table (reverb RAM latency 12). MU2000_ROM_DIR is the
# S-MU2000 ROM directory (mu2000_flash.bin, dump/, standin/sin-table.bin). Work files go to
# $MU2000_SIM_OUT/y3fw (default out/sim/y3fw); nothing ROM-derived is written elsewhere.
# Prints one line per chip; exits 1 on any difference.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
roms="${MU2000_ROM_DIR:?set MU2000_ROM_DIR to the S-MU2000 ROM directory}"
out="${MU2000_SIM_OUT:-$core/out/sim}"
w="$out/y3fw"
mkdir -p "$w/midi"
cases=("$@")
[ ${#cases[@]} -gt 0 ] || cases=(effects fxchange lofi drumrev dense)

ref="$("$core/ref/build.sh" | tail -1)"
cmake -Wno-dev -S "$core/sim" -B "$out" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$out" --target swp30_bench >/dev/null
python3 -I "$ref/tools/make_test_midi.py" "$w/midi" > "$w/midi/list.txt"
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
    secs=$(awk -v c="$c" '$1 == c { print $3 }' "$w/midi/list.txt")
    SMU2000_MEG_SKIP=0 SMU2000_SH2_JIT=0 SMU2000_MEG_JIT=0 MU2000_Y0_LOG="$w/$c.log" \
        "$ref/build/render" "$roms" "$w/midi/$c.mid" "$w/$c.wav" "$secs" --boot 8.000 --single > "$w/$c.render.txt" 2>&1
    python3 "$core/tools/y0log_to_stim.py" "$w/$c.log" "$w/$c" > /dev/null
    rm -f "$w/$c.log"
    for chip in master slave; do
        if r=$("$out/swp30_bench" "$w/wave32.bin" "$w/$c.$chip.txt" --sintab "$roms/standin/sin-table.bin" --rlat 12 --quiet 2>&1); then
            echo "y3fw $c $chip: $(tail -1 <<< "$r")"
        else
            echo "y3fw $c $chip: DIFFERENT: $(tail -1 <<< "$r")"; fail=1
        fi
    done
done
exit $fail
