#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# MU2000 Y0 reference checks (local: builds the patched S-MU2000 with ref/build.sh, so needs git,
# make and a C++20 compiler; tests/ci.sh is the ROM-free CI part):
#   1. test-ROM mode: each tests/y0/SEED.hex (tools/sh2_randprog.py gen SEED --extra 100) runs
#      on the reference (y0trace) to its stop PC; the trace has the instruction and write counts
#      and the SHA-256 in tests/y0/expected.txt, and a second run gives the same bytes;
#   2. opcode coverage of those traces against the reference's decoder (printed);
#   3. with MU2000_ROM_DIR (S-MU2000's ROM layout): S-MU2000's `piano` case rendered twice with
#      the firmware log on (MU2000_Y0_LOG): the PCM SHA-1 equals S-MU2000's tests/piano.json,
#      the two logs are identical, and the log hashes to the `fw piano` line of expected.txt.
#   --update   rewrite expected.txt from these runs
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
update=0; [ "${1:-}" = --update ] && update=1
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
ref="$("$core/ref/build.sh")"
bin=""   # the interpreter build (build/ or build-linux/ ...), not build-cosim/
for d in "$ref"/build*; do [ "$d" != "$ref/build-cosim" ] && [ -x "$d/y0trace" ] && { bin="$d"; break; }; done
work="$core/out/y0"; mkdir -p "$work"
exp="$here/y0/expected.txt"
fail=0; new=()
new+=("# seed stop_pc instructions writes sha256: y0trace on tests/y0/SEED.hex to its stop PC (tests/y0_check.sh)")
for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    python3 -c 'import sys; open(sys.argv[2], "wb").write(bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin"
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.regen.bin" --extra 100)"
    cmp -s "$work/$seed.bin" "$work/$seed.regen.bin" || { echo "seed $seed: generator no longer gives the committed image"; fail=1; }
    "$bin/y0trace" "$work/$seed.bin" 1000000 --stop-pc "$stop" > "$work/$seed.trace"
    "$bin/y0trace" "$work/$seed.bin" 1000000 --stop-pc "$stop" > "$work/$seed.trace2"
    cmp -s "$work/$seed.trace" "$work/$seed.trace2" || { echo "seed $seed: two runs differ"; fail=1; }
    last="$(grep '^I' "$work/$seed.trace" | tail -1 | cut -d' ' -f2)"
    [ "$last" = "00$stop" ] || { echo "seed $seed: stopped at $last, not $stop"; fail=1; }
    line="$seed $stop $(grep -c '^I' "$work/$seed.trace") $(grep -c '^W' "$work/$seed.trace") $(sha < "$work/$seed.trace")"
    new+=("$line")
    if [ $update = 0 ]; then
        grep -qx "$line" "$exp" || { echo "seed $seed: $line not in expected.txt"; fail=1; }
    fi
    echo "seed $seed: $line"
done
python3 "$core/tools/sh2_randprog.py" coverage "$ref" "$work"/*.trace

if [ -n "${MU2000_ROM_DIR:-}" ]; then
    python3 "$ref/tools/make_test_midi.py" "$work/midi" > /dev/null
    want="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pcm_sha1"])' "$ref/tests/piano.json")"
    for k in 1 2; do
        MU2000_Y0_LOG="$work/fw$k.log" "$bin/render" "$MU2000_ROM_DIR" "$work/midi/piano.mid" "$work/piano$k.wav" 5.000 --boot 8.000 > "$work/render$k.out"
    done
    got="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import fingerprint as f; print(f.make(sys.argv[2], None, 352800)["pcm_sha1"])' "$ref/tools" "$work/piano1.wav")"
    [ "$got" = "$want" ] || { echo "piano: PCM SHA-1 $got, S-MU2000 has $want"; fail=1; }
    cmp -s "$work/fw1.log" "$work/fw2.log" || { echo "piano: the two firmware logs differ"; fail=1; }
    line="fw piano $got $(sha < "$work/fw1.log")"
    new+=("# fw piano pcm_sha1 log_sha256: render with --boot 8, 5 s, MU2000_Y0_LOG (needs MU2000_ROM_DIR)")
    new+=("$line")
    if [ $update = 0 ]; then grep -qx "$line" "$exp" || { echo "piano: $line not in expected.txt"; fail=1; }; fi
    echo "$line"
    awk '$1=="S"{n++} $1=="O"{s++} END{printf "piano: %d samples, %d SWP30 accesses (%.3f per sample)\n", s, n, n/s}' "$work/fw1.log"
else
    echo "MU2000_ROM_DIR not set: firmware log check skipped"
    if [ $update = 1 ]; then
        while IFS= read -r l; do new+=("$l"); done < <(grep -E '^(# )?fw ' "$exp" || true)
    fi
fi
if [ $update = 1 ]; then printf '%s\n' "${new[@]}" > "$exp"; echo "wrote $exp"; exit 0; fi
[ $fail = 0 ] && echo "y0: PASS" || { echo "y0: FAIL"; exit 1; }
