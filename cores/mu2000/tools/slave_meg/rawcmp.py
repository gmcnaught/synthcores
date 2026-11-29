#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""rawcmp.py A.raw B.raw: compare two swp30_replay outputs (98 int32 a sample: 64 voices, MELO 0-15,
MEG sends 16-31, DAC pair). Prints the sample count, how many MELO and MEG-send values in A are
nonzero, and IDENTICAL-without-MEG or the first differing sample and columns."""
import array
import sys

a = array.array('i')
b = array.array('i')
with open(sys.argv[1], 'rb') as fa, open(sys.argv[2], 'rb') as fb:
    a.frombytes(fa.read())
    b.frombytes(fb.read())
if len(a) != len(b):
    print("LEN-DIFF")
    sys.exit()
cols = set()
first = None
nz_send = nz_melo = 0
for i in range(len(a)):
    col = i % 98
    if 80 <= col < 96 and a[i]:
        nz_send += 1
    if 64 <= col < 80 and a[i]:
        nz_melo += 1
    if a[i] != b[i]:
        cols.add(col)
        if first is None:
            first = i // 98
print("samples=%d melo_nonzero=%d send_nonzero=%d %s" % (
    len(a) // 98, nz_melo, nz_send,
    "IDENTICAL-without-MEG" if not cols else "DIFFERS first_sample=%d cols=%s" % (first, sorted(cols)[:12])))
