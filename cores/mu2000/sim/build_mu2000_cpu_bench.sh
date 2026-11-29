#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Builds the Y4a replay bench (hdl/mu2000_cpu.sv + sim/mu2000_cpu_bench.cpp) with Verilator into
# cores/mu2000/out/mu2000_cpu_bench/. Prints the binary's path.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
sh="$(cd "$core/../../modules/srg320-sh" && pwd)"
out="$core/out/mu2000_cpu_bench"
mkdir -p "$out"
jobs="${MU2000_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
verilator --cc --exe --build -j "$jobs" -O3 --x-assign fast --x-initial fast \
    -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT \
    --public-flat-rw --top-module mu2000_cpu -Mdir "$out" -o mu2000_cpu_bench \
    "$sh/core/SH_pkg.sv" "$sh/SH7604/SH7604_pkg.sv" "$core/hdl/sh2/sh2_regfile_1ce.sv" "$sh/core/SH_core.sv" \
    "$sh/SH7604/MULT.sv" "$core"/hdl/sh2/sh7043_*.sv "$core/../../modules/synthframe/hdl/panel/synthframe_hd44780.sv" \
    "$core/hdl/mu2000_board_io.sv" "$core/hdl/mu2000_sci4.sv" \
    "$core/hdl/mu2000_cpu.sv" "$here/mu2000_cpu_bench.cpp" >&2
echo "$out/mu2000_cpu_bench"
