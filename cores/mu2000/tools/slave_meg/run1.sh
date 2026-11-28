#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# MU2000: does a MIDI case need the slave SWP30's MEG? (local, needs the ROMs and ref/build.sh)
#   tools/slave_meg/run1.sh CASE MIDI SECONDS
# Renders the case with the Y0 log (--boot 8, JITs off), splits it per chip (tools/y0log_to_stim.py),
# counts each chip's MEG writes by kind (megcat.py: boot / after boot), replays both chips on the
# reference SWP30 (sim/swp30_replay --stats), and replays the slave again with every MEG write
# removed. "IDENTICAL-without-MEG" means the slave's 98 outputs a sample (voices, MELO 0-15,
# MEG sends, DAC) and its register reads are the same without its MEG. Needs out/sim/smeg/wave32.bin
# (the 32 MB wave memory, as tests/y3_fw_check.sh builds it). Prints one line.
set -uo pipefail
C="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="${MU2000_ROM_DIR:?set MU2000_ROM_DIR}"
W="$C/out/sim/smeg/work"; mkdir -p "$W"
WAVE="$C/out/sim/smeg/wave32.bin"; REP="$C/out/sim/swp30_replay"; SIN="$R/standin/sin-table.bin"
c=$1; mid=$2; secs=$3
SMU2000_MEG_SKIP=0 SMU2000_SH2_JIT=0 SMU2000_MEG_JIT=0 MU2000_Y0_LOG="$W/$c.log" \
  "$C/out/ref/build/render" "$R" "$mid" "$W/$c.wav" "$secs" --boot 8.000 --single > "$W/$c.render.txt" 2>&1 \
  || { echo "$c RENDER-FAIL"; exit 0; }
python3 "$C/tools/y0log_to_stim.py" "$W/$c.log" "$W/$c" > /dev/null; rm -f "$W/$c.log"
B=352800   # 8 s of boot at 44,100 Hz
cm=$(python3 "$S/megcat.py" "$W/$c.master.txt" /dev/null $B)
cs=$(python3 "$S/megcat.py" "$W/$c.slave.txt" "$W/$c.slave.nomeg.txt" $B)
st_m=$("$REP" "$WAVE" "$W/$c.master.txt" "$W/$c.m.raw" --stats --sintab "$SIN" 2>&1 >/dev/null | grep -i reverb | tr '\n' ' ')
st_s=$("$REP" "$WAVE" "$W/$c.slave.txt" "$W/$c.s.raw" --stats --sintab "$SIN" 2>&1 > "$W/$c.s.reads" | grep -i reverb | tr '\n' ' ')
"$REP" "$WAVE" "$W/$c.slave.nomeg.txt" "$W/$c.s0.raw" --sintab "$SIN" > "$W/$c.s0.reads" 2>/dev/null
cmp=$(python3 "$S/rawcmp.py" "$W/$c.s.raw" "$W/$c.s0.raw")
rd=$(cmp -s "$W/$c.s.reads" "$W/$c.s0.reads" && echo reads-same || echo reads-DIFFER)
echo "$c | M: $cm | M $st_m | S: $cs | S $st_s | slave $cmp $rd"
rm -f "$W/$c.m.raw" "$W/$c.s.raw" "$W/$c.s0.raw" "$W/$c.wav"
