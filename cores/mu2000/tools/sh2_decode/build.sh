#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Builds sh2_decode_dump (srg320's SH-2 decoder through Verilator) and writes the control table
# to the path given (default cores/mu2000/out/sh2_decode.bin). Prints the table's path.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/../.." && pwd)"
sh="$(cd "$core/../../modules/srg320-sh" && pwd)"
out="$core/out/sh2_decode"
table="${1:-$core/out/sh2_decode.bin}"
mkdir -p "$out"
verilator --cc --exe --build -O2 -Wno-fatal -Wno-lint -Wno-style --top-module sh2_decode_dump \
    -Mdir "$out" -o sh2_decode_dump "$sh/core/SH_pkg.sv" "$here/sh2_decode_dump.sv" \
    "$here/sh2_decode_dump.cpp" >&2
"$out/sh2_decode_dump" "$table" >&2
echo "$table"
