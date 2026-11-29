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
  every read and interrupt raise (`MU2000_COSIM_PERIPH_LOG=<file>` logs its operations), the
  SCI transmit lines, the port registers, every bus access's cost (the HDL BSC against the
  bus-timing model), the LCD bus reads (`hdl/mu2000_board_io.sv`) and the SCI4's reads and IRQ
  lines (`hdl/mu2000_sci4.sv`). `MU2000_COSIM_SCHED=1` lets the HDL scheduler
  (`hdl/sh2/sh7043_sched.sv`) make the catch-ups instead of forwarding the reference's, and
  compares its event time with the reference's every cycle. `MU2000_SCI_LOOP=1` (test-ROM mode)
  wires each SCI's transmit line to the other's receive line, one cycle later.
  `MU2000_COSIM_COVERAGE=<file>` (with `MU2000_COSIM_CHECK=1`) writes every retired opcode with
  its count (`tools/sh2_coverage.py`). Without `SMU_COSIM` the hooks are stubs and nothing
  changes. `sh2_cosim.cpp` is GPL-2.0-or-later (it links srg320's core).
- `patches/0005-y2-mtu-time-does-not-go-backwards.patch`: S-MU2000's MTU no longer lets time run
  backwards inside a cycle (plan, Y2).
- `patches/0006-y2-sci-hooks-and-no-reentry.patch`: hooks for the SCI lines and read-only state
  for the check's log; and a reference fix: the SCI's `internal_update` is not re-entrant. A
  clock start or stop inside a tick called the CPU's `internal_update`, which came back into the
  same SCI before its event had moved on, so the other direction ticked twice (plan, Y2).
- `patches/0007-y2-port-hooks.patch`: hooks for the port A/E pin values and writes, and the port
  and PFC registers for the check.
- `patches/0008-y2-sci4-timer-base.patch` (co-simulation builds only): an SCI4 access starts its
  timers from the CPU's cycle and ends the CPU's timeslice. Stock S-MU2000 counted them from the
  start of the current `run_cycles` chunk and fired them at the chunk's end (plan, Y2).
- `patches/0009-y2-midi-event-at-cycle-top.patch` (co-simulation builds only): when the run loop's
  `midi_step` starts an SCI clock with an event due now, the loop goes round again so the event
  fires at the top of that cycle; stock S-MU2000 had read the event time before `midi_step` and
  fired it at the end of the chunk (plan, Y2).
- `sh2_pipe_model.h`: the model. A port of `SH_core`'s control logic (stage registers, stall
  and split conditions, PC and fetch, the multiplier's busy counter), clocked once per CPU
  cycle, fed with the reference's executed instructions (PC, opcode, T before it) for branch
  outcomes and targets. Zero wait states; no interrupts yet.
- **Licence:** the patches are BSD-3-Clause, as S-MU2000. `sh2_pipe_model.h` and the decode
  table are derived from srg320's core and are GPL-2.0-or-later, as the core; a reference tree
  built with them is a local test harness and is not distributed.
