#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# MU2000 tests that need no ROMs and no reference build (the CI entry point):
#   1. y0: tools/sh2_randprog.py still gives the committed test images (tests/y0/SEED.hex),
#      whose reference traces are hashed in tests/y0/expected.txt (tests/y0_check.sh, local).
# Prints "mu2000 ci: N passed, N failed"; exits 1 on any failure.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
core="$(cd "$here/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
pass=0; failed=0
for hex in "$here"/y0/*.hex; do
    seed="$(basename "$hex" .hex)"
    stop="$(python3 "$core/tools/sh2_randprog.py" gen "$seed" "$work/$seed.bin" --extra 100)"
    if python3 -c 'import sys; sys.exit(open(sys.argv[2], "rb").read() != bytes.fromhex(open(sys.argv[1]).read()))' "$hex" "$work/$seed.bin" \
        && grep -q "^$seed $stop " "$here/y0/expected.txt"; then
        pass=$((pass + 1)); echo "== y0 image $seed: PASS"
    else
        failed=$((failed + 1)); echo "== y0 image $seed: FAIL"
    fi
done
echo "mu2000 ci: $pass passed, $failed failed"
[ "$failed" = 0 ]
