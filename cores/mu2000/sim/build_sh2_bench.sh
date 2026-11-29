#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds the Y1 SH-2 bench (srg320's SH_core + SH7604_MULT, sim/sh2_bench.sv + sh2_bench.cpp)
# with Verilator into cores/mu2000/out/sh2_bench/. Prints the binary's path.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
sh="$(cd "$core/../../modules/srg320-sh" && pwd)"
out="$core/out/sh2_bench"
mkdir -p "$out"
jobs="${MU2000_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
verilator --cc --exe --build -j "$jobs" -O3 --x-assign fast --x-initial fast \
    -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT \
    --public-flat-rw --top-module sh2_bench -Mdir "$out" -o sh2_bench \
    "$sh/core/SH_pkg.sv" "$sh/SH7604/SH7604_pkg.sv" "$core/hdl/sh2/sh2_regfile_1ce.sv" "$sh/core/SH_core.sv" \
    "$sh/SH7604/MULT.sv" "$here/sh2_bench.sv" "$here/sh2_bench.cpp" >&2
echo "$out/sh2_bench"
