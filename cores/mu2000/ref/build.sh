#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
# Builds the MU2000 reference: S-MU2000 at the pinned commit with this core's patches
# (ref/patches/*.patch), in its own tree. The S-MU2000 checkout named by S_MU2000_SRC is only
# cloned from, never changed.
#
#   ref/build.sh            prints the reference directory (its build/ holds y0trace, render)
#
# Also builds the Y2 co-simulation (build-cosim/: render and y0trace with srg320's SH_core,
# Verilated from sim/sh2_cosim.sv, in place of the interpreter; MU2000_COSIM=1 selects it at run
# time) when Verilator is installed. Set MU2000_NO_COSIM=1 to skip it.
#
# S_MU2000_SRC  a local S-MU2000 clone to clone from (default ../../../../s-mu2000 from here, the
#               workspace's checkout; else https://github.com/tarboh/S-MU2000)
# MU2000_REF    where the patched tree goes (default cores/mu2000/out/ref)
# MU2000_JOBS   parallel compile jobs (default: all processors)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
PIN=317b8fe4744a5b6e66733bbebe146084bf3186a6
src="${S_MU2000_SRC:-$(cd "$core/../../.." && pwd)/s-mu2000}"
[ -d "$src/.git" ] || src=https://github.com/tarboh/S-MU2000.git
dst="${MU2000_REF:-$core/out/ref}"
stamp="$dst/.synthcores-stamp"
want="$PIN $(cat "$here"/patches/*.patch "$here"/sh2_pipe_model.h "$here"/sh2_cosim.cpp | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)"

if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$want" ]; then
    rm -rf "$dst"
    git clone -q "$src" "$dst" >&2
    git -C "$dst" checkout -q --detach "$PIN"
    for p in "$here"/patches/*.patch; do git -C "$dst" apply "$p"; done
    # Y1: the pipeline timing model (GPL-2.0-or-later, from srg320's core) for y0trace --pipe
    cp "$here/sh2_pipe_model.h" "$dst/src/sh2_pipe_model.h"
    # Y2: the co-simulation glue (GPL-2.0-or-later, links srg320's core)
    cp "$here/sh2_cosim.cpp" "$dst/src/sh2_cosim.cpp"
    echo "$want" > "$stamp"
fi
jobs="${MU2000_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
make -C "$dst" -j"$jobs" y0 >&2
if [ "${MU2000_NO_COSIM:-0}" != 1 ] && command -v verilator >/dev/null; then
    sh="$(cd "$core/../../modules/srg320-sh" && pwd)"
    v="$core/out/vsh2_cosim"
    mkdir -p "$v"
    verilator --cc --build -j "$jobs" -O3 --x-assign fast --x-initial fast \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT \
        --public-flat-rw --top-module sh2_cosim -Mdir "$v" \
        "$sh/core/SH_pkg.sv" "$sh/SH7604/SH7604_pkg.sv" "$core/hdl/sh2/sh2_regfile_1ce.sv" "$sh/core/SH_core.sv" \
        "$sh/SH7604/MULT.sv" "$core/sim/sh2_cosim.sv" > "$v.log" 2>&1 || { cat "$v.log" >&2; exit 1; }
    # the SH7043 peripheral HDL checked beside the reference's (MU2000_COSIM_PERIPH=1)
    vp="$core/out/vperiph"
    mkdir -p "$vp"
    verilator --cc --build -j "$jobs" -O3 --x-assign fast --x-initial fast \
        -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-UNOPTFLAT \
        --top-module sh7043_periph_cosim -Mdir "$vp" \
        "$core"/hdl/sh2/sh7043_*.sv "$core/../../modules/synthframe/hdl/panel/synthframe_hd44780.sv" "$core/hdl/mu2000_board_io.sv" "$core/hdl/mu2000_sci4.sv" "$core/sim/sh7043_periph_cosim.sv" > "$vp.log" 2>&1 || { cat "$vp.log" >&2; exit 1; }
    rm -f "$dst/build-cosim/render" "$dst/build-cosim/y0trace"   # relink with the new libraries
    make -C "$dst" -j"$jobs" BUILD=build-cosim SMU_COSIM_DIR="$v" SMU_PERIPH_DIR="$vp" build-cosim/render build-cosim/y0trace >&2
fi
echo "$dst"
