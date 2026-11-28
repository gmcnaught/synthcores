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
- `patches/0003-y2-io-log.patch`: `MU2000_Y2_IOLOG=<file>` sums every CPU access to the board's
  devices (800000-FFFFFF) and the on-chip peripherals (FFFF8000-FFFF9FFF) by address, size and
  direction (count, first and last cycle and sample, up to 8 values); `MU2000_Y2_IOTRACE=<file>`
  writes each such access as a line. Nothing changes when unused.
- `patches/0004-y2-cosim-hooks.patch` and `sh2_cosim.cpp`: the co-simulation. In a tree built with
  `SMU_COSIM_DIR` (`build.sh` does it into `build-cosim/` when Verilator is installed),
  `MU2000_COSIM=1` runs srg320's SH_core (Verilated from `sim/sh2_cosim.sv`) in place of the
  interpreter, with the SH7043 bus-timing model in `sh2_cosim.cpp` (plan, "Y2"). `y0trace` then
  runs `MU2000_COSIM_CYCLES` cycles (default 100,000) and prints the writes;
  `MU2000_COSIM_TRACE=<file>` writes the device accesses (R/W, cycle, size, address, value) and
  `MU2000_COSIM_STATS=1` prints the counters at exit. `MU2000_COSIM_CHECK=1` adds the lockstep check:
  the interpreter shadows the core on its own state (reads fed from the core's, writes and
  R0-R15/PR/SR/GBR/VBR compared after every retired instruction, interrupts replayed).
  `MU2000_COSIM_PERIPH=1` runs the SH7043 peripheral HDL (`hdl/sh2`, Verilated from
  `sim/sh7043_periph_cosim.sv` into `out/vperiph`) beside S-MU2000's peripherals and compares
  every read and interrupt raise (`MU2000_COSIM_PERIPH_LOG=<file>` logs its operations). Without `SMU_COSIM` the hooks are stubs and
  nothing changes. `sh2_cosim.cpp` is GPL-2.0-or-later (it links srg320's core).
- `sh2_pipe_model.h`: the model. A port of `SH_core`'s control logic (stage registers, stall
  and split conditions, PC and fetch, the multiplier's busy counter), clocked once per CPU
  cycle, fed with the reference's executed instructions (PC, opcode, T before it) for branch
  outcomes and targets. Zero wait states; no interrupts yet.
- **Licence:** the patches are BSD-3-Clause, as S-MU2000. `sh2_pipe_model.h` and the decode
  table are derived from srg320's core and are GPL-2.0-or-later, as the core; a reference tree
  built with them is a local test harness and is not distributed.
