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
- `patches/0002-y1-pipe-model-and-stats.patch`: `y0trace --pipe <decode table>` times the run
  with the pipeline model of srg320's SH-2 (`sh2_pipe_model.h`, which `build.sh` copies into
  the tree's `src/`; the table from `tools/sh2_decode/build.sh`): the cycle fields become the
  model's retire and write cycles, as the HDL bench counts them. And `MU2000_Y1_STATS=<file>`
  on any tool counts, by address, PC-relative instructions in the delay slots of taken branches
  and `DIV1 Rn,Rn` (interpreter only). Neither changes anything when unused: S-MU2000's
  `piano` case keeps its PCM SHA-1 and the Y0 hashes are unchanged.
- `sh2_pipe_model.h`: the model. A port of `SH_core`'s control logic (stage registers, stall
  and split conditions, PC and fetch, the multiplier's busy counter), clocked once per CPU
  cycle, fed with the reference's executed instructions (PC, opcode, T before it) for branch
  outcomes and targets. Zero wait states; no interrupts yet.
- **Licence:** the patches are BSD-3-Clause, as S-MU2000. `sh2_pipe_model.h` and the decode
  table are derived from srg320's core and are GPL-2.0-or-later, as the core; a reference tree
  built with them is a local test harness and is not distributed.
