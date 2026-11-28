#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
# Builds the MU2000 reference: S-MU2000 at the pinned commit with this core's patches
# (ref/patches/*.patch), in its own tree. The S-MU2000 checkout named by S_MU2000_SRC is only
# cloned from, never changed.
#
#   ref/build.sh            prints the reference directory (its build/ holds y0trace, render)
#
# S_MU2000_SRC  a local S-MU2000 clone to clone from (default ../../../../s-mu2000 from here, the
#               workspace's checkout; else https://github.com/tarboh/S-MU2000)
# MU2000_REF    where the patched tree goes (default cores/mu2000/out/ref)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
PIN=317b8fe4744a5b6e66733bbebe146084bf3186a6
src="${S_MU2000_SRC:-$(cd "$core/../../.." && pwd)/s-mu2000}"
[ -d "$src/.git" ] || src=https://github.com/tarboh/S-MU2000.git
dst="${MU2000_REF:-$core/out/ref}"
stamp="$dst/.synthcores-stamp"
want="$PIN $(cat "$here"/patches/*.patch "$here"/sh2_pipe_model.h | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64)"

if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$want" ]; then
    rm -rf "$dst"
    git clone -q "$src" "$dst" >&2
    git -C "$dst" checkout -q --detach "$PIN"
    for p in "$here"/patches/*.patch; do git -C "$dst" apply "$p"; done
    # Y1: the pipeline timing model (GPL-2.0-or-later, from srg320's core) for y0trace --pipe
    cp "$here/sh2_pipe_model.h" "$dst/src/sh2_pipe_model.h"
    echo "$want" > "$stamp"
fi
jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
make -C "$dst" -j"$jobs" y0 >&2
echo "$dst"
