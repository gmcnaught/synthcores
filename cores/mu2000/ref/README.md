# cores/mu2000/ref

The MU2000 reference: [S-MU2000](https://github.com/tarboh/S-MU2000) (tarboh, BSD-3-Clause; it
contains MAME's SH7043, SWP30, SCI4 and HD44780 code, also BSD-3-Clause) at
`317b8fe4744a5b6e66733bbebe146084bf3186a6`, with this core's patches.

- `build.sh` clones the pinned commit into `out/ref` (from `S_MU2000_SRC`, the workspace's
  `../s-mu2000`, or GitHub), applies `patches/*.patch` and builds `y0trace` and `render`
  (`make y0`). It prints the tree's directory. The clone it starts from is not changed.
- `patches/0001-y0-trace-and-log.patch`: the test-ROM tracer (`src/y0trace.cpp`, a retire hook
  in the SH-2 interpreter, a write watch on the CPU bus) and the firmware log
  (`MU2000_Y0_LOG=<file>`). With the log off the output is unchanged: S-MU2000's `piano` case
  keeps its committed PCM SHA-1.
- **Licence:** the patches are BSD-3-Clause, as S-MU2000.
