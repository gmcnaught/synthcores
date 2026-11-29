# Yamaha MU2000 for MiSTer: scope and plan

SESSION-PLAN iteration 23, 2026-11-28 (user: "Approved", after the MU2000 feasibility check and
the S-MU2000 reference). The MU2000 (1999) is a full-rack General MIDI / GS / XG tone module with
32 parts on two MIDI inputs (64 over USB) and 128-note polyphony. Its parts are a Hitachi SH7043A
(SH-2) at 28 MHz running a 4 MB program ROM, two Yamaha SWP30 sound chips (AWM2 sample player,
MEG effects DSP and mixer, 64 voices each) reading a 32 MB wave ROM, 4 MB of sampling RAM, a
Yamaha SCI4 serial chip for the PLG boards, and an LCD with keys, a dial and LEDs. [OBS] marks what
was read in the reference or measured; [INF] marks inferences; [UNK] what is still open.

## Reference

- **S-MU2000** (https://github.com/tarboh/S-MU2000), pinned at
  `317b8fe4744a5b6e66733bbebe146084bf3186a6` (2026-11-12), checked out at `../s-mu2000`
  [OBS]. A BSD-3-Clause C++ emulator that runs the unmodified MU2000 firmware on MAME's device code
  (SH7043 core and peripherals, `swp30`, `sci4`, `hd44780`, `ymmu2000`; taken from MAME commit
  `1fb001f9`, 2026-09-06) without the rest of MAME.
- **S-MU2000 is the definition**, not MAME. MAME marks `mu500`, `mu1000` and `mu2000`
  `MACHINE_NOT_WORKING` and lists open SWP30 questions in `swp30.cpp`'s header [OBS, MAME
  `db140b2d`]. S-MU2000's `doc/upstream.md` lists 41 changes to MAME's SWP30 and SH7042 code
  (MEG branches, reverb RAM, the per-voice pitch EG, compressed-sample decoding, filter cutoff
  glide, CPU wait on SWP30 writes and others); only mamedev#16075 (two field widths) is in MAME
  [OBS]. Its output is checked against a real MU2000 recorded over S/PDIF, by 1/3-octave bands
  rather than by sample: at C4, 1,109 of 1,225 XG voices within 1.5 dB; 100 Performance-mode
  presets at a mean band difference of 0.61 dB, against 0.22 dB between two recordings of the same
  unit [OBS, README]. The HDL matches S-MU2000's integer behaviour; S-MU2000's error against a real
  MU2000 is out of scope.
- **Faithful path only:** S-MU2000 also has lighter modes that replace firmware or DSP work with
  C++ (`--native-fx`, `--native-engine`), virtual PLG boards and part mutes. The reference is the
  default path of `render` (all off) [OBS, `src/render.cpp`, `src/mu2000.cpp` `run_sample`].
- **Deterministic:** its regression suite (`make test`, 63 cases in `tests/*.json`) passes or
  fails on a SHA-1 of the output samples; its JIT and interpreter paths give byte-identical output
  [OBS, `doc/testing.md`, `doc/porting-macos.md`]. The reference harness uses the interpreter.
- **Build:** `make build/verify build/render build/statetest` on this Mac, 9 s; `build/verify`
  (no ROMs) passes [OBS, 2026-11-28]. Logging patches for the traces go in
  `cores/mu2000/ref/patches/` and are applied to a worktree of the pinned commit; `../s-mu2000`
  itself stays at the pin.
- **S-MU2000's own suite on this Mac with the user's ROMs** (2026-11-28): 62 of 63 render
  fingerprints equal [OBS]. `fxchange` gives `pcm_sha1` `19bf300c…` against the committed
  `f53261ca…` (envelope max difference 0.43%). It is the same with JIT on and off, threaded and
  single-threaded, at -O3 and at -O1 with ASan + UBSan (no reports on the interpreter path),
  arm64 and x86-64 (Rosetta), and at `6a18898`, the commit that recorded the fingerprint [OBS].
  The cause is outside this machine's builds [UNK: the author's ROM files or tool versions]. The
  gates use hashes recorded here. Under ASan the arm64 SH-2 JIT overflows a vector in
  `sh2_device::jit::init`; the reference harness runs the interpreter.
- **SH7040 series hardware manual** (Renesas rej09b0044, 2003-05-26; the user's copy, 925 pages)
  at `synth-projects/nuked-sc55/firmware/mu2000-mame/docs/` (gitignored), with a `pdftotext`
  copy. It is the definition where the reference is silent; where the two differ, the gates
  follow the reference and the plan lists the difference as a real-hardware item. Sections used:
  2 CPU (execution states), 6 INTC, 9 cache (`CCR` H'FFFF8740, not mapped in the reference),
  10 BSC, 12 MTU, 14 SCI, 16 mid-speed A/D (the SH7043A's), 17 CMT.
- **Upstream changes:** S-MU2000 is one person's project and still changing (last push
  2026-11-11). Moving the pin is a deliberate step: rerun every gate, record the changed hashes.

## ROMs

Installed 2026-11-28 from the user's MAME sets `mu2000.zip`, `mu500.zip` (the wave ROMs) and
`swp30.zip`, all nine files matching MAME's SHA-1s [OBS]: `synth-projects/nuked-sc55/firmware/mu2000-mame/`
(gitignored), with `mame/` as unzipped and `s-mu2000/` laid out the way S-MU2000 reads it
(`mu2000_flash.bin` built from the v2.01 halves, SHA-1 `3923cc54…74ac`, reset PC `00000BD4`, SP
`FFFFFFFC`; the wave ROMs and sine table as symlinks into `mame/`). Tests find it through
`MU2000_ROM_DIR` (the `s-mu2000/` directory). The files [OBS, README]:

| File | Size | Use |
|---|---|---|
| `mu2000_flash.bin` | 4 MB | program ROM as the CPU sees it (MAME's `mu2000-v2.01-h.bin` + `-l.bin`, word-interleaved; also rebuilt from Yamaha's updater `mu2r1_uw.zip`) |
| `dump/xv364a0.ic49`, `xv365a0.ic50`, `xw848a0.ic53`, `xw849a0.ic54` | 8 MB each | wave ROM, 32 MB, 32-bit words from 16-bit pairs |
| `standin/sin-table.bin` | 64 KB | the MEG's quarter-sine table: MAME's `swp30` device ROM `sin-table.bin` (SHA-1 `ab3aeacc…bf46`) |
| MULCD `hd44780u_b04.bin` | 4 KB | LCD character ROM, already in the MU50 set (`mu50-mame/mulcd/`) |

- Firmware v2.01 (2002-05-29) is the target; v1.01 (`xw87020.ic25`, `xw86920.ic24`) is in MAME's
  set too. With the user's ROMs, Y0 first reproduces S-MU2000's own `tests/*.json` hashes: equal
  hashes show the ROM set and our build of the reference match the author's.
- U3-style work (Y1, the SWP30 unit tests of Y3) needs no ROMs: generated programs, generated
  register streams and random wave data.

## Hardware [OBS, S-MU2000 `src/mu2000.cpp`, MAME `ymmu2000.cpp`]

| Part | Detail |
|---|---|
| CPU | SH7043A, 7 MHz × 4 = 28 MHz, mode 9 (no on-chip ROM, 32-bit space) |
| Memory map | 000000–3FFFFF program ROM (CS0, 32-bit); 400000–43FFFF 256 KB work RAM (CS1, 16-bit, the NVRAM); 800000–801FFF SWP30 master, 802000–803FFF SWP30 slave (CS2); C80000/E00000 LED latches and key rows; F00000 SCI4; 01000000–0107FFFF 512 KB DRAM |
| Serial | on-chip SCI0/SCI1 are MIDI IN A (parts 1–16) and B (17–32); SCI0 transmit is MIDI OUT. SCI4 talks to the three PLG slots |
| SWP30 ×2 | 64 voices each, 44,100 Hz. The slave's DAC is unused: slave outputs 4..17 go to master inputs 0..13, master outputs 4..13 to slave inputs 0..9, one sample late each way; the speakers take master outputs 0, 1 |
| Each SWP30 | AWM2 (streaming in four sample formats, two filter blocks, envelopes, LFO), MEG (384-step effects DSP with a 256 K × 16-bit reverb RAM), mixer |
| Panel | LCD (HD44780 busy flag needed for boot), keys in rows (MAME's SWS0–SWS5), a dial, LEDs |
| Not emulated by this core | USB (M37640), SmartMedia, PLG boards, A/D input (sampling records from it), digital out |

## Timing model [OBS, S-MU2000 `run_sample`, `run_cycles`]

- Per 44,100 Hz sample: the CPU runs 28,000,000 / 44,100 cycles (634 or 635, remainder carried),
  then the master and the slave SWP30 each make one sample. A CPU write to an SWP30 register acts
  on the sample being made.
- A write to the master SWP30 stalls the CPU for 440 cycles (`SWP_WRITE_CYCLES`, fitted to a
  measured 61.4 samples on hardware; `doc/upstream.md` #36). Peripheral events (timers, SCI) split
  the CPU's run at their cycle; an instruction that runs past the end of the sample's cycles is
  subtracted from the next sample's.
- This is simpler than the MU50's MAME rule (an access acts after
  floor(s × 441 / 100000) + 1 samples): the HDL runs the CPU's cycle quota, then the two chips.

## Layout

- `cores/mu2000/`: `hdl/` (board), `mister/`, `sim/`, `tests/`, `tools/`, `ref/` (patches and the
  reference harness), `cfg/`, `docs/`.
- **Reuse first (user, 2026-11-28):** take existing MiSTer-ecosystem HDL where it exists, change
  only what the MU2000 needs, and send general fixes back upstream.
- **SH-2 core: srg320's**, from `MiSTer-devel/Saturn_MiSTer` at `964714a0` (`rtl/SH/core/`:
  `SH_core.sv`, `SH_pkg.sv`, `SH_regfile.sv`, `SH_mem.sv`; parameter `VER` 0 = SH-1, 1 = SH-2)
  [OBS]. The same files are in `Arcade-PsikyoSH2_MiSTer` (identical blobs); `S32X_MiSTer` and
  srg320's own `SH` repository have older versions [OBS, last core commits 2026-06-17,
  2026-06-22 (older content), 2022-11-06].
    - Kept unchanged in `modules/srg320-sh/` with its source commit; MU2000 changes are separate
      patches or wrappers in `cores/mu2000/hdl/sh2/`. Fixes that are not MU2000-specific (found
      by the Y1 comparison) go to srg320 with the test program that shows them.
    - **Peripherals:** the SH7043 is an SH7040-series part: MTU, CMT, A/D, its own INTC priority
      registers, BSC and PFC. The Saturn core has the SH7034's (ITU, PFC, SCI, DMAC, INTC, BSC,
      WDT) and the SH7604's [OBS]. Reuse the SH7034's SCI, DMAC and WDT where the SH7043's
      registers match, adapt INTC, and write MTU, CMT, A/D, BSC and ports in the same style
      [INF; the register-by-register comparison against the reference's `sh_*.cpp` is the
      first Y2 task].
- **Unused CPU logic may be cut (user, 2026-11-28).** Instructions, addressing modes, pipeline
  paths and peripheral functions that the MU2000 firmware never uses may be removed from the CPU
  to save ALMs. Rules:
    - **Evidence first:** a cut needs the firmware's instruction and register coverage (the
      lockstep co-simulation over boot and the MIDI corpus, plus a static scan of the reachable
      code) showing the feature unused. The coverage list and the features cut go in this plan.
    - **Detect, don't assume:** in simulation a removed instruction raises a check failure (the
      bench stops with its PC); in the FPGA it takes the illegal-instruction exception, so a
      missed use shows as a firmware error, not silent wrong results.
    - **Upstreamable:** cuts are parameters or `ifdef`s added through patches in
      `cores/mu2000/hdl/sh2/`, never edits to `modules/srg320-sh/`, so the full core stays
      available and the parameters can be offered to srg320.
    - **Gates unchanged:** every Y1/Y2 gate passes with the cut core; the random-program gate runs
      on the instructions that remain.
    - Already out by the same rule: DMAC, DTC, WDT, UBC and the cache (the firmware writes `CCR`
      = 0) [OBS, Y2].
- **CPU timing: the pipeline is the definition.** `SH_core.sv` is a five-stage pipeline with
  instruction-fetch, load-use and bus-wait stalls (`IF_STALL`, `ID_STALL`, `EX_STALL`,
  `MAWB_STALL`, `BUS_WAIT`) [OBS]. The reference's `sh.cpp` charges fixed cycles per instruction
  (33 `icount` decrements) and ignores the BSC's wait states [OBS]. CPU timing moves SWP30 writes
  between samples, so the two must agree for a bit-exact output gate [INF]. The reference gets a
  timing patch (`ref/patches/`): a C++ model of the same pipeline stalls and the SH7043 BSC wait
  states programmed by the firmware. The pipeline follows Hitachi's SH-2 pipeline, so this is
  expected to move both closer to the real chip than MAME's counts [INF].
    - After the patch, S-MU2000's own `tests/*.json` hashes no longer apply; Y0 records them
      before the patch, and the corpus hashes after.
    - S-MU2000's 440-cycle stall after a master SWP30 write was fitted to hardware with MAME's
      timing [OBS, `doc/upstream.md` #36]. It is kept; whether it should shrink once the CPU
      is slower is open.
- `cores/mu2000/hdl/swp30/` (AWM2, MEG, mixer, the MELI/MELO link between two chips) is new: no
  SWP30 HDL exists [OBS, 2026-11-28]. The MU128, MU500 and MU1000 use the same SH7043 and SWP30
  [OBS, MAME `ymmu128.cpp`, `ymmu2000.cpp`]; the MU100 uses one SWP30 with an H8S/2655.
  `swp30/` moves to `modules/` when a second core needs it.
- From synthframe and the MU50: `midi_rx`, `midi_tx`, `audio_fifo`, `nvsave` (256 KB work RAM),
  `mem_ddr3` / `mem_arb`, `synthframe_hd44780` with the B04 ROM, the MU50's mulcd LCD drawing,
  `synthframe_panel_art` with MAME's `mu2000.lay` (CC0-1.0).

## Size [INF, to be checked by the first builds]

| Part | Estimate |
|---|---|
| External memory | 32 MB wave ROM, 4 MB program ROM, 4 MB sampling RAM, 2 × 512 KB reverb RAM, 512 KB DRAM, 256 KB work RAM. Reverb RAM and DRAM alone exceed the DE10-Nano's block RAM (about 700 KB in all), so all of these are in DDR3 or SDRAM, behind caches |
| Memory bandwidth | about 4× the MU50: 128 voices of wave reads and two MEGs' reverb RAM traffic per sample. Y0 measures accesses per sample from the traces; Y3 decides between DDR3 only (the MU50's cache and prefetch) and wave ROM in SDRAM (needs a 64 MB or larger module; 32 MB leaves no room) |
| Logic | the DE10-Nano has 41,910 ALMs and 112 DSP blocks. Measured (Quartus 17, standalone, 5CSEBA6, all pins virtual, 2026-11-28; `sim/syn/`): **both SWP30s on one AWM2/mixer datapath with both MEGs** (Y3e, `swp30_pair_syn`, with the reverb read prefetch and the lazy clear) 22,479 ALMs of which 1,295 hold virtual pins, so about 21,180, 23,205 registers, 148 M10K (64 of them the two cleared-word bitmaps), 49 DSP, +1.08 ns at 50 MHz (Y3d without them: about 18,160 ALMs, 72 M10K; two separate chips: about 26,280 ALMs and 74 DSP); srg320's SH-2 core with the SH7604 multiplier 1,813 ALMs, 3 DSP. The MU50's own fit (main, 2026-11-28, 29,760 ALMs, 80 DSP) less its H8 system (10,740 ALMs, 11 DSP) and its SWP00 (7,467 ALMs, 35 DSP) gives the framework: about 11,550 ALMs and 34 DSP (HDMI scaler 2,016 and 23 DSP, audio out 924 and 8 DSP, LCD 1,441, memory 727, LCD video 718, OSD, hps_io). **Total estimate** [INF]: framework 11,550 + SH-2 1,800 + the SH7043 peripherals and board devices the firmware uses 4,000-6,000 (the MU50's H8/3003 peripherals came to about 5,600 in its design; Y4a measured the whole CPU side at 14,872 ALMs: over this estimate) + sound 21,180 = about 38,500-40,500 ALMs (92-97 %) and 86 DSP (77 %), 148 M10K for sound of 553: **it fits only just** (the MU50 is at 71 %; Y3e's prefetch, forwarding and queues cost about 3,000 ALMs for the two MEGs). Further savings, in order of cost: a smaller prefetch queue or no prefetch for the slave's MEG (`PFQ`; the slave's MEG reads only for insertion effects on slave voices, PR #104), one MEG datapath for both chips (one MEG is 3,845 ALMs and 12 DSP; less the per-chip state it keeps, about 3,300 ALMs and 12 DSP saved; needs 2 x 384 steps, 838 clocks a sample with no reverb waits, so reverb read prefetch first: see Clock); CPU logic the firmware does not use (the SH-2 core is only 1,813); the panel art and scaler options. The no-slave-MEG option (`SLAVE_MEG = 0`) is not counted: the slave's MEG is used (PR #104) |
| Clock | **sound clock 50 MHz** (the MU50's core clock; the SH-2 needs its own 56 MHz for the 28 MHz CPU, Y1): a sample is 1,133 clocks. Measured (Y3d, `sim/swp30_pair_bench`): both chips with 64 dense voices each (both filters, no MEG program) 1,012-1,024 clocks a sample, never over the budget. The firmware through both chips (`tests/y3_pair_check.sh`; every sample identical): at reverb RAM latency 12, `spill` mean 764 and `dense` mean 808 clocks a sample (67-71 %), with 0.7-0.9 % of samples over 1,133 (worst 2,599 / 1,759 apart from the reverb clears) for the audio FIFO to absorb (to be checked in Y4/Y5); at latency 30 the mean is over the budget (1,137 / 1,260). So the reverb RAM must answer within about 12 clocks at 50 MHz, or the MEG fetches its reads ahead (the reads whose address uses no index register are known at the start of a sample: the MU50's `swp00_meg.sv` prefetch with store forwarding). Region clears at an effect change (up to 229,376 writes at boot, one a clock: 4.6 ms) stall the pair; the audio FIFO cannot cover them at boot and does not need to (no sound yet), but an effect change during play needs the clear behind the region's disable or a FIFO that covers it. **Y3e (prefetch and lazy clear, `hdl/swp30/swp30_meg.sv`):** the design latency is **40 clocks with the port taking one request every two clocks** (the MU50's bench modelled DDR3 at 12 clocks, the P2K's sound HDL was checked at 30-60 with BUSY every other clock, and `synthframe_mem_ddr3` takes one command every two clocks; the reverb port will also share the arbiter with the wave reads). Both chips through the firmware, every sample identical (`sim/swp30_pair_bench`, `--rlat L --rgap G`), final HDL at the design latency: `spill` mean 732.8 clocks a sample, 1,643 of 485,100 samples over 1,133 (1,518 of them under 1,500); `dense` mean 769.2, 2,124 of 573,300 over (2,031 under 1,500); worst 8,039 (the boot clear of 229,376 words, now 7,168 bitmap rows; was 230,043). On the build before the register stages, also at latency 2 / 12 / 30 with every clock taken: `spill` 614.9 / 626.3 / 660.2, `dense` 572.6 / 592.5 / 655.1 (Y3d without prefetch: 764 / 808 at 12, over the budget at 30). The FIFO depth is the smallest F for which the HDL, allowed at most F samples ahead of a consumer taking one sample every 1,133 clocks, never underruns: 8 samples at latency 12, **88 samples (2.0 ms) at latency 40 with a 1-in-2 port** |

## Milestones

| # | Milestone | Gate |
|---|---|---|
| Y0 | Reference | Patched S-MU2000 logs, per instruction, PC, opcode, registers, SR and cycle count; every bus access with its cycle; every SWP30 register access with chip, sample index and cycle; per-sample master and slave outputs and the MELI/MELO values. A test-ROM mode runs a generated program on the same machine. Same output on two runs. With the ROMs: S-MU2000's own `tests/*.json` hashes reproduced; a MIDI corpus rendered to hashes; accesses per sample counted for the size table |
| Y1 | SH-2 instruction set and timing | srg320's core (`VER` = 1) in Verilator runs generated test programs covering every SH-2 opcode the reference implements. Per retired instruction: PC, registers, SR, GBR, VBR, PR, MACH/MACL and memory writes identical to the reference, delay slots included; then the retire cycle identical to the patched reference's pipeline model, with and without wait states |
| Y2 | SH7043 peripherals and board | INTC, MTU, CMT, SCI0/1, A/D, ports, BSC, SCI4, the HD44780 busy flag, keys and LEDs. Random programs exercising them identical to the reference; then the firmware from power-on identical through boot and the first screen |
| Y3 | SWP30 | Fed generated register streams and random wave data, the HDL gives the reference's samples: AWM2 first, then the MEG and the mixer, then two chips with MELI/MELO. Then replayed `--trace-swp` logs of the corpus. Measures size, clocks per sample and memory accesses |
| Y4 | System bench | CPU + two SWP30s + LCD + keys + MIDI A/B from power-on: every corpus hash identical to the reference; LCD and LEDs identical |
| Y5 | MiSTer | Windows build meets timing; on the MiSTer: boots to the play screen, plays MIDI from MidiLink with no underrun at 128 voices, panel keys and dial work, the work RAM survives a reload, MIDI out matches the reference |

Y1 and Y3 run in parallel, as U1 and U3 did for the MU50: they share nothing but the bench.

## Status (2026-11-28)

| # | Result |
|---|---|
| Y0 | Done for the CPU and the firmware log; the corpus is Y4 work. `ref/build.sh` clones S-MU2000 at the pin into `out/ref`, applies `ref/patches/0001-y0-trace-and-log.patch` and builds `y0trace` and `render` (`make y0`; 13 s). The patch adds a retire hook to the interpreter (`sh2.cpp`), a write watch to the CPU bus (`membus.h`), the test-ROM tracer `src/y0trace.cpp` and the firmware log (`MU2000_Y0_LOG`: every SWP30 register access as chip, read/write, register, value, sample index, CPU cycle; every sample's master and slave outputs and the 14 + 8 MELI/MELO values). **Test-ROM mode** runs an image as the program ROM of the full MU2000 board (memory map, peripherals idle) with the interpreter: one `I` line per retired instruction (PC, opcode, R0–R15, SR, GBR, VBR, PR, MACH, MACL, cycle) and one `W` line per write (cycle, size, address, data), the writes before the instruction that made them. `tools/sh2_randprog.py` (seeded) emits every instruction form of the reference's decoder once in shuffled order plus N at random; coverage, by the reference's own decoder tables parsed from `sh.cpp`: **141 of 142 handlers retired** in every program; SLEEP left out (needs an interrupt). Seeds 1–4 (`--extra 100`, 7.3 KB images, `tests/y0/*.hex`): 680–704 instructions and 46–52 writes each to the stop PC, no backward jump except the TRAPA round trips; two runs byte-identical; hashes in `tests/y0/expected.txt`. **Firmware** (ROMs from 2026-11-28): S-MU2000's `piano` case (`--boot 8`, 5 s) gives its committed PCM SHA-1 `13827a14…` with the log on and off; two logged runs identical (44.9 MB, SHA-256 in `expected.txt`). Boot to MIDI reception: 7.959 s (`render` without `--boot`). SWP30 accesses: 212,656 over 573,300 samples (0.37 a sample; 0.044 during the 8 s boot, 0.89 after, most of them slave writes: master 12,471 W / 7,158 R, slave 192,003 W / 1,024 R); at most 100 in one sample (boot, sample 234,359). `tests/y0_check.sh` (local) checks all of this; `tests/ci.sh` checks the generator still gives the committed images. The other 62 of S-MU2000's `tests/*.json` hashes are not rerun here |
| Y1 | Done for the instruction set and for timing with zero wait states; wait states (BSC) and interrupts are the next slice. **Bench** (`sim/sh2_bench.sv`, `sim/sh2_bench.cpp`, `sim/build_sh2_bench.sh`): srg320's `SH_core` (`VER` = 1) and `SH7604_MULT` wired as `SH7604.sv` does, memory in C++ (zero wait states), CE on every other clock as the Saturn drives `CE_R` (the register file writes its second port in the clock after a CE edge; CE on every clock loses a write: a post-increment followed by a load to the same register). Program order is rebuilt from sequence tags advanced on the core's own stage conditions (hierarchical references): registers from the WB writes, SR/GBR/VBR from EX, MACH/MACL from the multiplier, writes from MA. After reset the bench zeroes R0-R15, PR, MACH and MACL as the reference has them (undefined on the chip). **Semantics** (`tools/y1_compare.py`): seeds 1-4 and 2,300 random seeds (5-2304, `--extra 300 --div1-distinct`): 2,853,765 instructions and 212,161 writes, **0 differences**. Before `--div1-distinct`, 52 of 300 seeds differed, all at `DIV1 Rn,Rn`. Differences by class: srg320 bugs **0**; reference quirks **1** (below); bench errors **4** (no falling edge on the asynchronous reset, so the multiplier started busy; MACH/MACL changes tied to a later multiply whose first operand the multiplier accepts while busy; CE on every clock; the register file's simulation start values). **Timing** (`ref/sh2_pipe_model.h` in `y0trace --pipe`, and `tools/sh2_pipe_run.cpp` on a saved trace): retire cycle of every instruction and cycle of every write identical to the HDL on all 2,304 seeds and the slot test. `tests/y1_check.sh` (local, 58 s: 200 random seeds, semantics and cycles) PASS; `tests/ci.sh` runs the HDL on the committed images and the slot test against the reference's `--pipe` hashes (`tests/y1/expected.txt`). **Firmware** (`MU2000_Y1_STATS`, S-MU2000's `piano`, `dense` and `effects` cases, 8 s each from power-on: 341-348 M instructions and 12.3 M taken delay slots per run): `DIV1 Rn,Rn` never runs; one PC-relative instruction in a delay slot runs, `MOV.L @(0x60,PC),R2` (D218) at 000404 in the slot of the RTS at 000402, twice during boot |
| Y2 | HDL done for every unit the firmware uses, each checked beside the reference inside the co-simulation: CMT, INTC, MTU (channels 0/1/3), SCI0/1, the die-A A/D pair, ports A/E + PFC, BSC, the board's LCD bus and latches, the SCI4, and the catch-up scheduler (second slice: "Y2: the second slice" below). Not yet: the peripherals answering the CPU in an HDL-only system (Y4), and the HDL INTC fed by the HDL units' raises rather than the reference's (Y4). **Firmware use** surveyed (patch 0003, `MU2000_Y2_IOLOG`) and compared with srg320's SH7034 units, register by register (Y2 sections below): reuse-with-changes for SCI and INTC; write MTU (ch 0, 1, 3), CMT, the die-A A/D pair, BSC, PFC/ports; DMAC, DTC, WDT, UBC and the cache are unused. **Bus timing** from the SH7040-series hardware manual (Rev. 6.00, section 10) and the firmware's BSC settings. **Reference timing by co-simulation** (`sim/sh2_cosim.sv`, `ref/sh2_cosim.cpp`, patch 0004, `MU2000_COSIM=1`): srg320's core runs inside S-MU2000 with the bus-timing model. Plumbing check (`tests/y2_check.sh`): the write sequence (size, address, data) equals the interpreter's on the four Y0 images and 40 generated programs (seeds 100-139), with the BSC's reset waits. **Firmware v2.01 under the co-simulation:** boots to MIDI reception in **8.730 s** against S-MU2000's 7.959 s (+0.771 s, +9.7%); the first 8.73 s take 268.7 M cycles, 175.3 M of them (65%) bus waits, 3,680 interrupts, 645,562 refreshes. `piano` 3 s after boot: the note sounds 1.254 s after boot (S-MU2000 1.253 s), last 3 s RMS 432.1 and peak 2,449 (S-MU2000 432.2, 2,450). Master SWP30 writes: median gap 500 cycles (S-MU2000 454), so the firmware spends about 46 more cycles per write between the 440-cycle stalls; keeping S-MU2000's fitted total (61.4 samples for 68 writes, `doc/upstream.md` #36) would mean a stall of about 394 [INF; kept at 440 until re-fitted]. **Independent CPU check in firmware mode** (`MU2000_COSIM_CHECK=1`): S-MU2000's interpreter runs in lockstep beside the core on its own CPU state; when the core retires an instruction the interpreter executes it with its data reads answered by the values the core read (address and size checked), its writes compared with the core's, then R0-R15, PR, SR, GBR and VBR compared; each interrupt the core takes (its exception steps, tagged in `sim/sh2_cosim.sv` as in the Y1 bench) is replayed before the handler's first instruction, including a second, higher-level one accepted before that instruction issues. Boot and `piano` 3 s: **67,689,107 instructions and 5,373 interrupts, 0 mismatches**; the run with the check gives a byte-identical WAV and the same boot time (the check does not move time). The two faults the first run found were in the check (nested interrupts sharing a tag; the interpreter's own cycle counts advancing time), not in the core. Instruction fetches are not compared (the interpreter fetches from the same memory). Patches 0003/0004 change nothing when unused: `tests/y0_check.sh` (piano PCM SHA-1 `13827a14…`) and `tests/y1_check.sh` (200 seeds) pass. Speed: about 1.3 M CPU cycles a second (an 8.7 s boot in 3.5 min). **Peripheral HDL, first unit: the CMT** (`hdl/sh2/sh7043_cmt.sv`), a port of S-MU2000's lazy CMT model (counter and CMF change only at catch-up points: CMCSR/CMCNT reads at time - 1, event ticks at time, the global `internal_update` after writes), with an eagerly advanced copy of each channel's next match so a catch-up is a compare and an add. **Peripheral HDL check** (`MU2000_COSIM_PERIPH=1`, `sim/sh7043_periph_cosim.sv`): the HDL runs beside S-MU2000's peripherals inside the co-simulation and sees every operation theirs see, in order (reads compared, writes, every catch-up hooked at `sh7042_device::internal_update`), interrupt raises counted on both sides. Random programs (`tools/sh7043_periph_prog.py`, 1,500 register operations each, every clock select, CMIE, starts and stops, CNT/COR writes while running, byte accesses): **100 of 100 seeds identical** (480,556 operations, 67,582 reads, 311,168 CMI raises); seed 48 first found a fault in the HDL (the next-match copy kept the old progression when a CMCSR write changed the clock select in the cycle an event tick had moved the match forward), fixed. Firmware boot + `piano` 3 s: **6,681,494 CMT reads compared, CMI1 raised 34,227 times on both sides, 0 mismatches** (before that fix); after it, `tests/y2_check.sh 40 --firmware` from a fresh reference build: 44 CPU programs and 40 peripheral programs identical, boot + `piano` 1 s 56,509,929 instructions and 6,681,341 CMT reads, 25,047 CMI1 raises, 0 mismatches. **INTC** (`hdl/sh2/sh7043_intc.sv`, port of the reference's `sh_intc` with srg320's SH7034 INTC register layout: IPRA-H through the priority-slot table, ICR level/edge per IRQ, ISR, pending on-chip vectors cleared when taken, lowest vector on a tie): the check feeds it every raise, IRQ line change (including S-MU2000's USB IRQ2 keep-alive) and taken interrupt the reference's INTC sees, and compares its request (level, vector) with the reference's at the start and end of every cycle. Random programs (now also IPR/ICR/ISR words and bytes, random SR masks, a handler on every vector): **100 of 100 seeds identical** (7,247,794 operations, 318,183 interrupts taken); firmware boot + `piano` 3 s: **6,778,519 operations, 0 mismatches**. **MTU channels 0, 1, 3** (`hdl/sh2/sh7043_mtu.sv`, `sh7043_mtu_ch.sv`; channels 2 and 4, external and chained clocks, PWM, phase counting and buffer modes not built: unused by the firmware): the reference's lazy update points over an eagerly stepped counter (compare and overflow flags committed to TSR, and raised, at the update points; events as `recalc_event`). Interrupt raises compared per vector for all HDL units. Random programs (now also MTU TCR/TIER/TSR/TGR/TCNT/TSTR, bytes and words): **100 of 100 seeds identical** (11,066,104 operations, 3,073,823 MTU raises, 356,113 interrupts taken); firmware boot + `piano` 3 s: **6,786,055 operations, 6,685,253 reads, 1,873 MTU and 34,227 CMT raises, 0 mismatches**, CPU lockstep 0 mismatches, WAV identical. Two faults found on the way: the reference's `update_counter` let time run backwards within a cycle (an event at `now`, then a CPU access at `now - 1`: the unsigned delta wrapped, the counter stepped back and every enabled compare was raised), fixed in the reference by patch 0005 (S-MU2000's own `piano` hash unchanged); and the HDL counted that cycle again after a TCNT write, fixed. **Second slice:** see "Y2: the second slice" below. |
| Y3 | AWM2, mixer, MEG and the two-chip link done and sample-exact. Y3d: both chips on one AWM2/mixer datapath (`NCHIP = 2`) with the voice stage in three overlapped stages and each MEG overlapping the voices: 18,160 ALMs and 49 DSP for both chips, both dense in 1,024 clocks a sample at 50 MHz; the firmware through both chips identical on every sample (`tests/y3_pair_check.sh`: `spill` 485,100 samples at reverb latency 2, 12 and 30, `dense` 573,300 at 12 and 30). Y3e: reverb reads prefetched by a lookahead with store forwarding and region clears made lazy (a cleared-word bitmap): both chips through the firmware within the 50 MHz budget at reverb latency 40 with a 1-in-2 port (mean 733-769 clocks a sample, an 88-sample audio FIFO), a clear costs a bitmap row per 32 words (worst sample 8,039 clocks, was 230,043), identical on every gate (Size table, Clock row; measurements below). Open: the full-design fit. `ref/swp30/` is S-MU2000's `swp30.cpp/.h` and `mamecompat.h` at the pin, copied by `tools/swp30_ref_extract.py` (C++ effects mode, save states and MEG JIT cut by exact text; the interpreter runs; bench counters added). `hdl/swp30/swp30.sv` + `swp30_pkg.sv` + generated `swp30_tables.svh` (`tools/swp30_tables.py`): one voice at a time through the pitch EG, streaming (8/12/16-bit and compressed, scaling, loops and loop adjust, one-shot end and release, backwards, finetune), interpolation, both filter stages with glides, the IIR pair, envelope, volume, LFO (all four types, the chip's random sequence), then the 96-input mixer; register reads, key-on masks, internal ports 0/4/6. The MEG is taken as an empty program (the reference's state until the CPU loads one): m20-m2F hold the previous sample's sends, the DAC outputs stay 0. Gate (`sim/swp30_bench`, `--vcheck`): every sample's 64 voice outputs and 32 mixer outputs, every read, the wave words read and every voice record after every sample equal to the reference. `tools/swp30_stimgen.py` seeds 1-9 (0.25-1 s, 362,025 samples), and seeds 101-102 on the real 32 MB wave ROM (local, not committed): identical. Coverage (seed 2): every format x scale x compression mode, backwards, one-shot ends, all 16 modes of both filters, gliding, LFO types 0-3, pitch EG moving, all envelope stages. CI (`tests/ci.sh`): seeds 11-14, 0.5 s each, with stimulus and reference-output hashes pinned in `tests/y3/expected.txt` **Second step (throughput, 2026-11-28):** `hdl/swp30/swp30.sv` restructured into overlapped stages in voice order: F1 requests each voice's wave words one a clock ahead of the others (the words of a voice are contiguous: one burst), F2 assembles them (8/12/16-bit extract and scaling; compressed decode a byte a clock), P prepares the next voice's record (pitch EG, LFO values, pitch sum, interpolation and pitch tables) while C runs the current one, C runs one voice in 6-12 clocks (2-4 when silent), M adds to the mixer sums (4 outputs a clock, terms then sums) and takes the 32 MEG/MELI inputs while it is idle between voices. Arithmetic unchanged: every gate above still identical (seeds 1-9 at 0.5 s, 198,450 samples; CI seeds 11-14; real-ROM seeds 101-102 and a dense real-ROM case), plus `swp30_stimgen.py --dense` (all 64 voices sounding, both filters on, routed to every output; formats 1, 0123 and 3) and wave latencies of 2, 20, 40 and 60 clocks. Standalone Quartus 17 fits: `sim/syn/winbuild_syn.sh swp30_syn` and `sh2_syn` (Size table) **Third step (MEG and two chips, 2026-11-28):** `hdl/swp30/swp30_meg.sv`, the effects DSP as S-MU2000's `meg_state::run_program` runs it, one step a clock in a lockstep pipeline (fetch; m/r read; operands with the forward from the step three ahead, both multiplier products; branch/skip, ALU, flags, t; the reference's delayed index, memory and t slots, the m/r writes with the random draws, the reverb RAM access). m and r in RAM (64 x 32, 128 x 32), the program and constants in five 384 x 16 RAMs, offsets 128 x 16; the 24 LFO values made before each run from the sine table (st port); reverb RAM on an in-order request port (rv) shared with the CPU's reverb RAM registers and region clears; the run follows the mixer (sample_step, then the program) and hands the random seed back. Register map: constants, offsets, LFOs, commit, program address and data, map, region enable and clear, reverb RAM address and data. **Gate** (`sim/swp30_bench --vcheck`; the reference with its quiet-region skipping off, `SMU2000_MEG_SKIP=0`): every sample's voice and mixer outputs, DAC pair and reads, and after every sample m, r, t, p, the flags, both index registers, the memory write value and the LFO counters (the reference's three pending writes applied), the reverb RAM every 4,096 samples and at the end. `swp30_stimgen.py --meg` (random instructions over every field, constants, offsets, LFOs, maps, region enables and clears, CPU reverb RAM accesses, program rewrites while running, reads of every MEG register): seeds 1-9 and 20-107, 97 seeds, 1,062,810 samples, at reverb RAM latencies 2, 7, 20 and 40 clocks with and without refused requests: **identical**. Bugs found on the way: the program word select bit, the m/r RAM written a clock late (a hole in the forward), the skip target kept across samples (`run_program`'s is local), the ALU at 48 bits (seed 42: a product plus a register shifted by 15 then by 4 needs 54). **Firmware** (`tools/y0log_to_stim.py` splits a Y0 log into one stimulus per chip, MELI from the other chip's logged MELO; real wave ROM and sine table, reverb RAM latency 12): S-MU2000's `effects`, `fxchange`, `lofi`, `drumrev` and `dense` cases (`--boot 8`, 573,300-793,800 samples each), both chips: **identical** on every sample (voices, mixer outputs, DAC pair, the 1,024-135,080 reads of each run, the reverb RAM at the end; `effects` master also with `--vcheck`, every voice record and the MEG state after every sample): 10 runs, 6,623,820 chip-samples. The single-chip reference replays reproduce the logged DAC pairs on every sample (`effects`, `dense`). S-MU2000 with its quiet-region skipping on (its default) gives the same WAV as with it off on `effects` and `fxchange`. Local script: `tests/y3_fw_check.sh` (needs `MU2000_ROM_DIR`). In these five cases the slave plays no sound (its MELO is zero throughout). **Two chips** (`sim/swp30_pair_bench`, MELI from the other HDL chip's MELO of the previous sample, clamped to +-2^26, as `mu2000::run_sample`): a firmware case with 16 parts of held six-note chords (`spill`, voices on the slave; 485,100 samples, 115,331 with nonzero slave MELO): both chips' DAC pairs and MELO identical to the log on every sample. CI: seeds 61 (MEG) and 62 (MEG, reverb latency 20, refused requests) in `tests/y3/expected.txt` |
| Y4 | **Y4a (CPU side) done:** `hdl/mu2000_cpu.sv` is the CPU half of the core in HDL: srg320's SH-2 on a CE every clock (`hdl/sh2/sh2_regfile_1ce.sv`), the SH7043 peripherals (`hdl/sh2/sh7043_periph.sv`), the SCI4, the on-chip RAM, the board latches and the LCD on synthframe's HD44780, with a memory request port for ROM/RAM/DRAM and a device port for the SWP30s. The HDL INTC takes the HDL units' interrupts (`MU2000_COSIM_HWINT=1`). **Replay** (`sim/mu2000_cpu_bench`): the firmware's device accesses from boot plus 1 s of `piano` (272,438,185 CPU cycles, 6,900,068 device accesses) identical to the co-simulation trace. Standalone fit at 50 MHz: 11,764 ALMs, +4.26 ns (MTU channels 1 and 3 registers only, SCI4 timers as countdowns); about 2,300 ALMs over the full design's budget (next steps below). Details: "Y4a: the CPU side in HDL" below. Not yet: Y4b, the system bench with both SWP30s from power-on and the corpus hashes |

**Y3 measurements** (second step; one chip; `sim/swp30_bench`, which times a sample from its start to its end
("engine") apart from the register writes before it):

| Measure | Value |
|---|---|
| Engine clocks a sample | dense worst case (64 sounding voices, both filters on): 752-760 for any format, 754 on the real wave ROM. Random stimuli (seeds 1-9): mean 512-855, max 815-1,565; the maxima are compressed voices pitched up to +8 octaves (`pitch` 0x1fff), which decode up to 256 bytes a voice a sample at one byte a clock (real-ROM seed 101: max 1,856). First slice: mean 2,170-2,850 |
| Per voice (C) | load 1, interpolation and pitch step 1, filter stages 2-3 each (Chamberlin 3, IIR forms 2), filter result and envelope 1, IIR pair 2, volume and write back 1: 6-12 clocks; a silent voice 2-4. The 32 MEG/MELI mixer inputs overlap the voices |
| Register writes | a write takes 4-5 clocks between samples (read, modify, write of the voice record); a key-on scans the 64 channels. Y0 counted at most 100 SWP30 accesses in one sample (boot) and 0.89 a sample after it. Not on the engine's time above |
| Wave reads | per chip a sample: dense 12-bit mean 152, max 165 words; mixed formats 126 / 138; compressed only 81 / 115; random stimuli up to 310 (high-pitched compressed voices). The HDL reads exactly the reference's words |
| Wave latency | up to 32 words in flight (`DQD`): a latency of L clocks only delays the start of a sample, so the dense case takes 757 + (L - 2) clocks up to L = 40 (796); at L = 60 the window limits it (933). The memory must take a request every clock and answer in order; each voice's words are one contiguous run, so on `synthframe_mem_ddr3` (64-bit words, burst reads, one command every two clocks) a voice is one burst (adapter not written yet) |
| Reverb RAM | the firmware's own effect program in S-MU2000 on the real ROMs (MIDI case `effects`, Hall 1 + chorus + variation): 68 accesses a sample on the master MEG (18 writes, 50 reads), 0 on the slave; at most 128 a chip (memory instructions are on every third step) |
| Fit (one chip) | Quartus 17, 5CSEBA6, all pins virtual: 9,914 ALMs (631 of them hold virtual pins), 8,934 registers, 56 M10K (109,452 bits), 25 DSP; setup slack at 50 MHz +2.03 ns (slow 100 C) / +1.73 ns (slow -40 C), Fmax 55.7 / 54.7 MHz. Worst paths: interpolation into `s1`, the LFO random step, the IIR pair. The 4-bit products (mixer attenuation, filter volumes) are shifts and adds and the filter and IIR multipliers are shared between the states that use them: 49 DSP blocks before |
| Fit (srg320 SH-2) | `SH_core` (VER = 1) + `SH7604_MULT`: 1,813 ALMs, 981 registers, no M10K, 3 DSP; +3.41 ns at 50 MHz, Fmax 60.3 MHz |
| MEG clocks (third step) | 419 a sample with no reverb RAM waits: the sends into m20-m2F and the 24 LFO values (one sine table read each) in about 27, then 384 steps one a clock, the pipeline fill and the index flush. It runs after the mixer, so a sample is now AWM + mixer + MEG: the dense worst case about 760 + 419 = 1,180, over the 1,133 of 50 MHz. Firmware cases at reverb latency 12: engine max 1,114-1,499 (`dense` master the highest) |
| Reverb RAM latency (MEG) | a read lands two steps after its request and the step that uses it (an m write from the read port) waits for it. S-MU2000's `effects` (Hall 1, chorus, variation; master, 37.5 accesses a sample): MEG 419 clocks a sample at latency 2, mean 687 / max 918 at 12, mean 1,171 / max 1,818 at 30. The firmware's programs use most reads right away, so DDR3 latency must be hidden: see the Clock row of the Size table. Y3e: `effects` master mean 662 clocks a sample (MEG 462, 48.5 waiting) at 12; `lofi` 34.5, `drumrev` 51.7, `fxchange` 56.1 waiting. About 90 % of the firmware's reads come from the queue |
| Reverb RAM traffic | the firmware's programs: master 33-44 accesses a sample (mean, five cases), slave about 1 (it runs no effect in these cases); a region clear at an effect change writes up to 128 K words (229,376 at boot), one a clock here: 4.6 ms at 50 MHz, a stall the MiSTer's audio FIFO must cover or the clear must run behind the region's disable. Y3e: the clear sets bitmap bits instead (below) |
| Read prefetch (Y3e) | `swp30_meg.sv`: a lookahead walks the program from the start of the sample (R_PRE, about 40 clocks before step 0), one step a clock, with its own copies of the steps' memory fields (o[62], o[37:33]) and the offsets. For timing it is staged: the copies are read at a register address with a two-entry buffer behind them; the step's region comes from a 32-entry table made at the start of the sample (the map is fixed for a sample); L1 computes a read's address into L2's register and L2 makes the request; S4's writes reach the queue the clock after (with a bypass for the entry S4 takes that clock); the bitmap is met the clock after the request, so the memory must answer a read 2 or more clocks after it. It requests each read whose address is fixed: offset, map, enables and the sample counter are fixed for a sample; the index registers once every index-writing step at or before step - 3 has passed S4 (a queue of the index writers it has passed; the pending index slots applied oldest first). Requests wait in a 16-entry queue in step order; S4 takes the head for its step instead of requesting (a skipped step drops it); S4's writes go into the queued entries for the same address (all for later steps), so a read requested before a write it follows in the program still returns what the reference reads. The memory must keep request order. In the firmware's `effects` program 34 of the 50 reads have addresses fixed for the sample; 16 use an index written 3-12 steps earlier (7 index-writing steps), so they still wait, but each cluster's reads go out back to back |
| Lazy region clear (Y3e) | `LAZY_CLEAR` (default on): one bit a reverb RAM word in 32 block RAMs of 8 K x 1 a chip (64 M10K for both), set by a clear 32 words a clock (a 128 K-word region in 4,096 clocks) and by a sweep after reset (8,192 clocks, as the reference's RAM starts at 0; a sample or register access waits for it), cleared by any write; a read of a word whose bit is set returns 0. The memory itself is not cleared. `sim/swp30_bench` compares the reverb RAM as the bitmap shows it. A power-on `initial` loop made Quartus build the bitmap from registers (547,317 of them), hence the sweep |
| Gates (Y3e) | `tests/ci.sh` (y0, y1, y3) on the final HDL; seeds 303, 309, 314 (latency 40, 7, 20; refused requests, a 1-in-2 port) on the final HDL and 18 random MEG seeds (300-317, `--meg`, 0.25 s, `--vcheck`: every MEG register, index and LFO counter after every sample, the reverb RAM as the bitmap shows it) at reverb latency 2, 7, 20 and 40, with and without refused requests and with a 1-in-2 port on the staged build before its last lookahead fix: identical; the firmware on the final HDL: one chip, master, at latency 12 (`effects`, `fxchange`, `lofi`, `drumrev`: one run per effect program; the slave's MEG makes no reverb access in them) and both chips (`spill`, `dense`) at latency 40 with a 1-in-2 port: identical. On the build before the register stages (the same reads and writes in a different order of clocks) also every case on both chips at 12 and both chips at 2, 12 and 30: identical (numbers in the Size table) |
| Fit (one chip with the MEG) | Quartus 17, 5CSEBA6, all pins virtual: 13,847 ALMs (706 of them hold virtual pins: about 13,140), 12,865 registers, 64 M10K (158,604 bits), 37 DSP; the MEG alone 3,829 ALMs, 12 DSP, 8 M10K (program and constants 5 x 512 x 16, m, r, offsets). Setup slack at 50 MHz +1.11 ns (slow 100 C) / +0.80 ns (slow -40 C), Fmax 52.9 / 52.1 MHz; the worst paths are still the voices' interpolation into `s1`. The first build had the program RAM as flip-flops (384 deep: Quartus 17 infers block RAM here only for a full address range; 30,028 ALMs) and a -8.0 ns path from the random seed through two LCG steps into the r RAM's write data (now the next two seeds are kept in registers) |
| Voice stages (Y3d) | C split into three stages on three voices at once (`hdl/swp30/swp30.sv`): X load, interpolation, pitch step, glides, LFO (2 clocks); Y the filter stages and the envelope (2-7); Z the IIR pair, volume, write back (3). Only X draws from the seed and only Z writes the record, so the order is the reference's. One chip, dense worst case (64 voices, both filters Chamberlin): 927 clocks a sample with the serial MEG (was 1,177), so about 508 for voices and mixer (was 758) |
| Two chips, one datapath (Y3d) | `NCHIP = 2`: voice records and mixer entries per chip in the same block RAMs ({chip, index}); the active chip's sample counter, seed, keyon mask and internal address swap with a bank; master then slave each sample, as `mu2000::run_sample`; MELI wired inside (the master's 0-13 from the slave's MELO of the sample before, the slave's 0-5, 8, 9 from the master's, clamped to +-2^26). Each chip keeps its own MEG, which runs while the datapath does the other chip's voices and its own next sample's: X waits for the MEG only before a random LFO step, the mixer before the MEG's returns; of the commands only the MEG's registers and keyon wait for it. `SLAVE_MEG = 0` (debug only: the slave's MEG is used, PR #104) builds the slave as an empty program. Both chips dense (64 voices each, `sim/swp30_pair_bench --clocks-only` on two `--dense` stimuli): 1,012-1,024 clocks a sample, never over 1,133 |
| Fit (two chips, one datapath) | Y3e (prefetch, lazy clear): 22,479 ALMs (1,295 hold virtual pins: about 21,180), 23,205 registers, 148 M10K (850,476 bits), 49 DSP; setup slack at 50 MHz +1.26 ns (slow 100 C) / +1.08 ns (slow -40 C), Fmax 53.4 / 52.9 MHz. The first Y3e build failed timing at -9.85 ns (Fmax 31 MHz): the lookahead's region, address, advance decision and the copies' read address were one combinational path, and the forwarding compared the port's address mux; hence the register stages (Read prefetch row). Y3d: 19,457 ALMs (1,295 hold virtual pins: about 18,160), 20,965 registers, 72 M10K (315,020 bits), 49 DSP; setup slack at 50 MHz +0.72 ns (slow 100 C) / +0.53 ns (slow -40 C), Fmax 51.9 / 51.4 MHz; the worst paths are in a MEG (`d3.sm` to `p`). Two separate chips would be about 26,280 ALMs and 74 DSP: the shared datapath saves about 8,100 ALMs and 25 DSP. Before the voice-stage split the same pair was 19,546 ALMs and -0.26 ns (Fmax 49.4 MHz) |

### Y2: the second slice (2026-11-28)

Each unit is a port of the reference's model with only what the firmware uses (the cut rules),
checked as the CMT was: beside the reference inside the co-simulation (`MU2000_COSIM_PERIPH=1`),
random programs (`tools/sh7043_periph_prog.py`, 1,500 operations each, 2 M cycles) and the
firmware. Random-program numbers are for 100 seeds each, all identical (0 mismatches).

| Unit | HDL | What the check compares | 100 seeds |
|---|---|---|---|
| SCI0/1 | `hdl/sh2/sh7043_sci_ch.sv`: S-MU2000's lazy SCI (baud events every divider cycles, aligned when the clock starts; 16 per bit, receive sampled at 8). Asynchronous, internal clock only (CA = 0, CKE = 0, as SMR 0 / SCR 70 in the firmware); 7/8 bits, parity, 1/2 stop bits | registers, ERI/RXI/TXI/TEI raises, both transmit lines every cycle; receive-line changes are operations; in test-ROM mode `MU2000_SCI_LOOP=1` wires each SCI's transmit to the other's receive | 11,967,921 operations; 711 ERI, 611 RXI, 2,676 TXI, 1,401 TEI raises; 21,158 transmit edges |
| A/D pair (die A) | `hdl/sh2/sh7043_adc_ms.sv`: two mid-speed units with S-MU2000's SCAN fix and its "free running" scan (ADIE off: no events, ADDR read from the input) | ADDR/ADCSR/ADCR reads, ADI0/ADI1 raises; the analog inputs are the reference's board values | 11,075,997 operations (with the SCI); 1,243,665 ADI0 and 984,025 ADI1 raises |
| Ports A/E + PFC | `hdl/sh2/sh7043_port.sv`: DR/IOR (reads mix in the pins where IOR is input; port A bits 31-24 absent) and PACRH/PACRL/PBCR/PCCR/PECR/IFCR as registers; ports B, C, D, F not built | reads (the pins are the value the reference's board returned, from a hook), and A/E DR/IOR and PACRH/PACRL every cycle | 10,372,720 operations |
| BSC | `hdl/sh2/sh7043_bsc.sv`: the registers and the bus-timing model's cost engine (areas, widths, waits, CS extension, IW3, DRAM page mode, CBR refresh) | the cost of every bus access against `ref/sh2_cosim.cpp`'s, and the refresh count | 16,952,117 operations, 29,618,643 bus costs, 279,470 refreshes on both sides |
| Board I/O | `hdl/mu2000_board_io.sv`: the HD44780 on port E as S-MU2000 models it (busy for 10/410 LCD cycles = 1,037/42,518 CPU cycles), C80000 row select and key read, E00000 LEDs, D80000 latch | every LCD bus read (busy flag, address, data) and latch read | 16,308,612 operations, 19,666 board operations (all units) |
| SCI4 | `hdl/mu2000_sci4.sv`: four transmitters with their timers (16 x div of 8 MHz in CPU cycles as the reference rounds: 56 x div, one less for nine divisors), status, FIFO, interrupt lines; the receiver is not built (no PLG board: the lines stay high) | reads, IRQ0 (channels 0/1) and IRQ1 (channel 3) every cycle | in the all-units runs below |
| Scheduler | `hdl/sh2/sh7043_sched.sv`: catch-ups as the reference makes them: at the top of the first cycle at or after the event time (recomputed only after a catch-up), and at now - 1 after a write that calls `internal_update` (each unit flags those: CMT, MTU, SCI, A/D) | `MU2000_COSIM_SCHED=1`: the reference's catch-ups are not forwarded; the event time against the reference's `event_cycles()` every cycle | 10,204,959 operations, 11,227,380 scheduler steps against the reference's 6,103,653 catch-ups (it repeats nested ones at the same time) |

All units together with the scheduler and the SCI4 (`MU2000_COSIM_SCHED=1`, `MU2000_SCI_LOOP=1`):
**100 of 100 seeds identical** (8,507,497 operations; 33,089,966 bus costs; 7,483,602 scheduler
steps against the reference's 4,318,867 catch-ups and the event time equal every cycle; 23,748
SCI4 operations and 13,426 SCI4 timer steps; 22,862 board operations; 587 ERI, 421 RXI, 1,850 TXI,
1,078 TEI and 1,830,639 ADI raises). Seed 99 of the first all-units run crashed S-MU2000 itself
(the interpreter build too): the A/D channel walk (below) indexed past the analog-input callbacks
into another callback; the generator now always stops a scan before changing CH/SCAN. After that
fix, 300 seeds through the interpreter build: no crash.

**Firmware** (boot, then S-MU2000's MIDI cases, under the CPU lockstep check and the peripheral
check with every unit but the SCI4 and the scheduler; the reference's catch-ups forwarded): `piano`
3 s 67,689,107 instructions, `dense` 2 s 61,631,902, `effects` 2 s 62,113,034; 0 CPU and
0 peripheral mismatches in each; per run about 7.0 M peripheral operations and 6.8 M reads, the
BSC's cost of 72.2 M / 66.1 M / 66.7 M bus accesses with 778,264 / 711,913 / 711,913 refreshes on
both sides, 181,652 / 186,087 / 189,694 board operations (the LCD), 14 / 183 / 53 MIDI bytes
received (RXI), no ADI (the firmware's scan is free running). Boot to MIDI reception 8.730 s, as
before (these three runs predate patch 0009). **With the scheduler and the SCI4 as well**
(`MU2000_COSIM_SCHED=1`, patches 0001-0009): `piano` 3 s under the CPU lockstep 67,690,134
instructions, 0 CPU mismatches; `piano` / `dense` / `effects` 0 peripheral mismatches each, with
6.92 M / 6.94 M / 6.93 M peripheral operations, 78,286 / 144,526 / 90,060 scheduler steps against
the reference's 41,407 / 101,830 / 53,542 catch-ups and the event time equal every cycle,
12,282 SCI4 operations and 29,110 SCI4 timer steps, 181,273 / 185,660 / 189,477 board operations,
72.2 M / 66.1 M / 66.7 M bus costs, and 33,085 / 40,476 / 33,674 CMI raises on both sides. Boot to
MIDI reception 8.730 s. `tests/y2_check.sh 40 --firmware` (sched mode): PASS (44 CPU programs, 40
peripheral programs, boot + `piano` 1 s 56,509,923 instructions, 0 mismatches).

**Firmware instruction coverage** (for the cut rules; `MU2000_COSIM_COVERAGE`,
`tools/sh2_coverage.py`, the three runs above, 191,434,043 retired instructions): 110 of the
reference's 142 handlers retired. **Never retired:** ADDV, AND.B @(R0,GBR), BSRF, CLRMAC, DMULS.L,
LDC Rm,GBR, LDC.L @Rm+,SR, LDC.L @Rm+,VBR, LDC Rm,VBR, LDS Rm,MACH, LDS Rm,MACL, LDS Rm,PR,
MAC.L, MAC.W, the six GBR-relative MOVs (MOV.B/W/L @(disp,GBR) both ways), MOV.W Rm,@-Rn (MOVWM in
the reference's names), NEGC, OR.B @(R0,GBR), SETT, SHAL, SLEEP,
STC.L VBR,@-Rn, SUBV, SWAP.B, TAS.B, TST.B @(R0,GBR), XOR.B @(R0,GBR). Most retired: BT 25.0 M,
MOV.W #imm 21.4 M, EXTU.W 21.2 M, MOV.W @Rm 20.7 M, TST #imm 20.1 M. DIV1 retires 891,726 times
and never as DIV1 Rn,Rn (the Y1 difference). These are three short runs (boot, a few seconds of
MIDI, no panel keys, no MIDI out, no SysEx): panel menus, the demo and bulk dumps can reach more,
so a cut needs those runs too and a static scan of the reachable code (the cut rules).

**Reference fixes in this slice** (patches; the gates follow the patched reference):
- **0006, the SCI's `internal_update` is not re-entrant.** In stock S-MU2000 a clock start or stop
  inside a tick (the receiver stopping when the line is still high at count 8) calls the CPU's
  `internal_update`, which comes back into the same SCI before its event time has moved on: the
  transmitter ticked twice and the event moved two steps. One baud generator serves both
  directions on the chip. The firmware would hit it when MIDI in and MIDI out overlap on SCI0
  [INF; not seen in the three runs, which send no MIDI out].
- **0008 (co-simulation builds only), SCI4 timers start at the access.** Stock S-MU2000 counts a
  timer started by a CPU access from the start of the current `run_cycles` chunk and fires it at
  the next chunk boundary after its expiry; with the fix it counts from the access and the access
  ends the timeslice, so it fires at its expiry.
- **0009 (co-simulation builds only), MIDI-in events at the top of the cycle.** The run loop reads
  the event time, then feeds the MIDI line (`midi_step`): a start bit starts SCI0's clock with an
  event due at once, but the chunk is cut from the old event time, so the SCI ticked up to a chunk
  later. Found by the scheduler check at the end of boot (cycle 244,429,864): the reference held
  the event time at the current cycle for 20 cycles. With the fix the loop goes round again and
  the event fires at the top of that cycle; the HDL scheduler does the same after a receive-line
  change from the run loop.
- 0007 adds hooks only (the port pins, the port and PFC registers).

**Reference items the random programs avoid** (as the manual asks; recorded, not fixed):
- **A/D channel change during a scan:** with ADIE on, lowering CH (or clearing SCAN) while a scan
  runs, or with ADST already written 0 while an ADIE scan finishes, makes the reference's channel
  count past 3 (`m_channel` is an `int`): it writes `m_addr[]` and reads the analog-input callbacks
  out of range (S-MU2000 crashed on seed 99) and never sets ADF. The manual (section 16) says to
  clear ADST and stop the conversion before changing the mode or channel; the generator clears
  ADST and waits out the scan before every CH/SCAN change.
- **Refresh period shorter than a refresh:** RTCSR with refresh on while RTCOR is small (period
  2 cycles, refresh 4-7) makes the reference's bus cost grow without bound (the HDL loops at most
  64 refreshes an access). The firmware sets RTCOR (period 422) before RTCSR; the generator does
  the same and keeps periods of 66 cycles or more.
- **Long reads that span a cut port:** a long read at FFFF83B0 also reads port F (not built).

**Synthesis notes for Y4/Y5:** done in Y4a. The SCI's clock start is a 48-clock restoring
division after an SMR/BRR write; the BSC refreshes one step per query, holding the CPU until the
refreshes due are done ("Y4a: the CPU side in HDL").

### Y4a: the CPU side in HDL (2026-11-28)

- **Clocking:** one 50 MHz clock; the SH-2's CE is on every clock (the register file
  `hdl/sh2/sh2_regfile_1ce.sv` writes both ports on the CE clock, B winning on the same register;
  a live-value table over four RAMs). Virtual time `now` counts CE clocks; the peripheral
  catch-ups, scheduler steps and bus costs run with CE low. The budget is 1,133 clocks a sample
  for 635 CPU cycles (28 MHz / 44,100).
- **Pipelined units for timing:** every peripheral operation is one request on the `x_op` port
  with a `busy` handshake: MTU recalculation 4 clocks, CMT 4 clocks, SCI and A/D event arithmetic
  a clock later, the scheduler's minimum in two steps, the INTC as a two-stage tree with a
  `settled` flag, the BSC cost in two clocks (a lower bound first), registered input stages in
  the peripheral top and the SCI4. The co-simulation (`ref/sh2_cosim.cpp`) waits on the same
  handshake, so every gate still checks the pipelined HDL.
- **Gates:** `tests/y2_check.sh 10` (14 CPU programs, 10 peripheral programs), the firmware
  co-simulation (56.5 M instructions, 0 mismatches) and the replay below.
- **Replay** (`sim/mu2000_cpu_bench`, `--lat L` cycles of memory latency, `--memlog`): boot plus
  1 s of `piano`, 272,438,185 CPU cycles, 6,900,068 device accesses, 53,578,198 memory requests,
  0 mismatches. Clocks a CPU cycle and samples over the 1,133-clock budget (the latency 12 and
  40 runs and the first latency-2 run are on the build before the input register stages):

| Build, memory latency | Clocks a cycle | Waiting for memory | Samples over budget |
|---|---|---|---|
| final, 2 | 1.418 | | 0.146 % (628; longest run 3, a 1-sample FIFO) |
| with the input registers, before the exact peripheral cost and the CMT's early commit, 2 | 1.517 | 13.8 % | 0.508 % (2,178; longest run 275, a 36-sample FIFO) |
| before the input registers, 2 | 1.437 | 14.6 % | 0.141 % (603; longest run 3) |
| before the input registers, 12 | 3.388 | 61.9 % | 98.6 % |
| before the input registers, 40 | 8.893 | 83.5 % | 99.4 % |

  The input register stages (peripheral top, SCI4) and the two-clock BSC cost first added 21.8 M
  clocks (1.517 a cycle). Two changes took them back (final: mean 900 clocks a sample, median
  962): an on-chip peripheral access takes its cost from the lower bound, which is exact there (no
  external bus, no refresh; 90 % of the BSC-cost waits), and the CMT commits a read or catch-up
  on its clock 1 (no register changes; the firmware reads the CMT 1.2 M times in 40 M cycles,
  which were 4.8 M busy clocks).
- **Caches** (`tools/mu2000_cache_sim.py` over the replay's request log, set-associative LRU):
  ROM reads are 90.3 % of requests, work RAM 8.4 %, DRAM 1.2 %. ROM 32-byte lines: 8 KB 2-way
  99.60 %, 16 KB 4-way 99.85 %, 32 KB 4-way 99.93 %; work RAM 16 KB 2-way 99.33 %; DRAM 64-byte
  lines about 96.9 % at any size. Every request through DDR3 is too slow (table), so Y5 puts a
  cache answering hits in 2 clocks in front of DDR3 for each area: about 125,000 misses in the
  replay with 16 KB caches, about 5 M clocks at 40 clocks a miss (1.3 % of the latency-2 total).
- **Fit** (`sim/syn/cpu_syn`, Quartus 17, standalone, all pins virtual), current (commit
  3eb65c4): **11,764 ALMs, 8,641 registers, setup slack at 50 MHz +4.26 ns (slow 100 C) /
  +3.61 ns (slow -40 C)**. The first fit was 6.9 MHz; the paths cut on the way were the bus-cost
  and scheduler arithmetic, the MTU/CMT event recalculation and the address decode into the
  device units (pipelined: 14,951 ALMs, +2.91 / +2.73 ns). Then:

| Change | ALMs | Slack (slow 100 C / -40 C) |
|---|---|---|
| Pipelined, exact peripheral cost, CMT early commit | 14,951 | +2.91 / +2.73 |
| MTU channels 1 and 3 as registers only (`sh7043_mtu_reg.sv`) | 12,419 | +2.46 / +2.12 |
| SCI4 timers as countdowns (17-bit cycles to expiry, no 48-bit times) | 11,764 | +4.26 / +3.61 |

  By unit before the trims (14,872 ALMs): MTU 4,367 (channels 0/1/3: 1,473 / 1,148 / 1,478),
  SH-2 core and multiplier 1,812, CMT 1,389, HD44780 1,363, SCI4 1,253, SCI0/1 518 / 584, CPU top
  829, BSC 683, INTC 463, scheduler 365, A/D 212 x 2, ports 118.
- **Trimmed units:** the v2.01 firmware never starts MTU channel 3 and never sees channel 1's
  count (no interrupt enabled, TCNT and TSR never read; Y2 survey). `sh7043_mtu_reg.sv` keeps
  their registers; an operation that would show a count (a TCNT or TSR read after the channel
  ran, an interrupt enable while it runs) raises `trim`, which sets `unknown_access` (the replay
  bench counts them: 0 in boot + 1 s `piano`). `sh7043_periph`'s `MTU_FULL` selects the full
  channels; the co-simulation keeps all three full for the random programs.
- **Area against the budget** [INF]: framework 11,550 (its 1,441-ALM LCD is the HD44780 here) +
  sound 21,180 + CPU side 11,764 - 1,363 = about 43,130 of 41,910 (103 %), before Y5's caches
  and DDR3 arbiter (about 1,000). About 2,300 ALMs still to find.

### Y4a: next steps (2026-11-29)

1. **Eager timers in place of the reference's lazy model.** S-MU2000's peripherals are lazy
   (`sh7042.cpp` `internal_update(t)`: each unit catches up on 64-bit absolute times; the CPU
   keeps one cached earliest event, recomputed only at a catch-up) because stepping every timer
   every cycle is slow in software. The HDL copied that algorithm, which costs the 48-bit times,
   the scheduler and the catch-up operations. In hardware a timer that steps every cycle is free;
   the reference's visible behaviour has to be kept only where it differs from an eager timer (an
   event time set during a cycle fires at the next top; the cached event time going stale after a
   write that does not call `internal_update`). The SCI4 conversion (countdowns) saved 52 % of the
   unit and 1.8 ns of slack. Order: CMT (1,389), MTU channel 0 (about 1,470 with its share of the
   MTU top), SCI0/1 (1,102), the A/D pair (424), then the scheduler on cycles-left values (365)
   and the BSC's bus-free and refresh times (683). Each step gated by `tests/y2_check.sh` (20
   seeds for the unit changed) and the full replay (0 mismatches); refit after each.
2. **If the CPU side cannot close the gap:** one MEG datapath for both SWP30s (about 3,300 ALMs,
   costs sound clocks: see the Size table).
3. **Commit the latency profile with the final build** (the latency 12 and 40 rows are on the
   build before the input registers) when Y5's cache design is fixed.
4. **Y4b:** the system bench: `mu2000_cpu` with both SWP30s (`hdl/swp30/`) from power-on, MIDI A/B
   in, corpus hashes against S-MU2000, LCD and LEDs identical.
5. **Y5:** MiSTer top: DDR3 behind 16 KB 2-way caches for ROM and work RAM (32-byte lines, hits
   in 2 clocks) and 64-byte lines for DRAM (cache simulation above), MidiLink, NVRAM, LCD, the
   full fit on winbuild, then the smoke test on the MiSTer.

### Y1 comparison points in `SH_core` [OBS, `modules/srg320-sh/core`]

- Pipeline IF, ID, EX, MA, WB (`PIPE.ID`, `.EX`, `.MA`, `.WB`, then `.WB2`). An instruction with
  more than one state (`DecInstr_t.LST` > 0, counted by `STATE` at ID) goes down the pipeline as
  several entries with the same `IR` and `PC`.
- **Retire point:** the clock with `EN && CE && !WB_STALL && !INST_SPLIT`
  (`WB_STALL = BUS_STALL | MAWB_STALL`) on which `PIPE.WB` moves to `PIPE.WB2`; `PIPE.WB.PC` and
  `PIPE.WB.IR` name the instruction. The register file is written there (`REGS_WAN/WAD/WAE`,
  `REGS_WBN/WBD/WBE`; 5-bit numbers, R0–R15 and PR = 16). Which entry is an instruction's last
  state is not carried in `DecInstr_t`: the Y1 bench records `STATE == ID_DECI.LST` at issue and
  follows it down, or a simulation-only field is added in `cores/mu2000/hdl/sh2/` (not in
  `modules/srg320-sh/`).
- SR, GBR and VBR are written at EX (`PIPE.EX.DI.CTRL.W`, `!EX_STALL`), MACH/MACL in
  `SH7604_MULT` (`MAC_SEL/OP/WE` from MA), memory writes on the bus (`BUS_WR`, `BUS_A`,
  `BUS_DO`, `BUS_BA`) at MA. So the HDL has no single moment with the whole state of one
  instruction: the Y1 comparator rebuilds the state after each instruction in program order from
  these writes, and compares it with the reference's `I` line; `W` lines compare with the bus
  writes in order.
- Fields both sides give: PC, opcode, R0–R15, SR, GBR, VBR, PR, MACH, MACL, and writes as
  (size, address, data). Cycles differ by design until the reference's timing patch (Y1): the
  reference's `cycle` is `total_cycles` after the instruction (`sh.cpp` counts, no stalls);
  the HDL's is its CE count at the retire point.
- MAME's delay-slot rule: the interpreter sets PC to the branch target before it runs the slot
  instruction, so a PC-relative instruction in a slot would use the target address.
  `sh2_randprog.py` keeps PC-relative instructions, branches, TRAPA, RTE and SLEEP out of slots.

### Y1 findings

- **`DIV1 Rn,Rn` (Rm = Rn):** the reference (MAME's `sh.cpp`) follows the manual's C description
  literally: it shifts R[n], then adds or subtracts R[m], which is the shifted value. srg320 reads
  both operands before the shift, as a one-cycle datapath does. Which one the chip does is not
  known; the firmware never executes it (above). `sh2_randprog.py --div1-distinct` keeps it out
  of the Y1 gate; the plan keeps the difference.
- **PC-relative instructions in a delay slot:** the SH-1/SH-2 programming manual's note (as quoted
  in the j-core list, 2016-07) gives "the starting address of the branch destination + 2" as the
  PC. MAME sets PC to the target before it runs the slot instruction, which gives the same; and
  srg320 gives the same for MOVA, MOV.W and MOV.L @(disp,PC) in the slots of BRA, BSR, BT/S, JMP,
  BRAF and RTS (`tools/sh2_slotpc.py`, identical traces). All three agree; the firmware runs one
  such instruction (000404, above).
- **Undefined encodings:** MAME's decoder ignores some bits of the `0000` and `4000` groups (for
  example 0108 runs as CLRT); srg320's decodes them as illegal instructions. The generator emits
  only the defined encodings.
- **Pipeline timing rules** (what the model ports, by class; one issue state per cycle):
    - Issue states: 1, except BT/BF and BT/S/BF/S taken 2 (not taken 1); BRA, BSR, JMP, JSR,
      RTS, BRAF, BSRF 2; MUL.L, DMULS.L, DMULU.L 2; MAC.L, MAC.W 2; STC SR/GBR/VBR,@-Rn 2;
      LDC @Rm+,SR/GBR/VBR 3; AND/OR/XOR/TST.B #imm,@(R0,GBR) 3; RTE 4; TAS.B 4; TRAPA 7.
    - IF/MA contention: one bus, so an instruction with a data access in EX while the next
      32-bit instruction word is due (the instruction in ID at a word boundary) splits for one
      cycle (`INST_SPLIT`), unless the decoder marks the next instruction issue-disabled (`IID`).
    - Load-use: a load to Rn (including STS MACx, which reads the multiplier at MA) followed by an
      instruction that reads Rn (or R0 implicitly) splits for one cycle.
    - Multiplier: after MUL.L, DMULS.L, DMULU.L and MAC.L 4 cycles, MULS.W and MULU.W 1, MAC.W 2,
      a multiplier access that needs the result (STS, LDS, CLRMAC, the second operand of the next
      multiply) holds the whole pipeline (`BUS_WAIT`); a first operand is accepted while busy.
    - A taken branch refetches from its target; a taken branch without a delay slot (BT, BF,
      TRAPA) turns the instruction after it into a NOP.
- **For upstream (srg320):** nothing so far. The CE requirement (CE low at least every other
  clock, for the register file's second write port) is how the Saturn drives the core, not a bug;
  the MU2000 core must do the same, so the SH7043 at 28 MHz needs a 56 MHz clock with CE at half
  rate.
- **Still open:** wait states (the SH7043's BSC: CS0/CS1 2 waits, CS2 3, CS3 2 plus idle states,
  as MAME's comments say the firmware programs) in the bench and the model; interrupts and the
  exception sequences in the model; and running the reference's `total_cycles` (and so its
  peripherals and the SWP30 sample boundary) from the model instead of `sh.cpp`'s counts, which
  changes S-MU2000's own hashes (Y2/Y4). **Y2 answer:** the reference's timing now comes from the
  core itself (co-simulation, "Y2" below), with the bus timing from the manual; the pipeline model
  stays as the instruction-level timing check and does not need interrupts or wait states.

### Y2: what the firmware uses, and what srg320's SH7034 gives [OBS]

**Firmware use** (`MU2000_Y2_IOLOG`, patch 0003: every CPU access to 800000-FFFFFF and FFFF8000-FFFF9FFF
summed by address, size and direction; S-MU2000's `dense` case, 8 s boot + 6 s, interpreter):

| Unit | Registers the v2.01 firmware touches | Use |
|---|---|---|
| BSC | BCR1 `2006`, BCR2 `400C`, WCR1 `2322`, DCR `C534`, RTCSR `0006`, RTCNT `0`, RTCOR `00D2` (each written at boot only) | CS3 8-bit, CS1/CS2 16-bit, CS0 32-bit (mode pins); waits CS0 2, CS1 2, CS2 3, CS3 2; CS assert extension on CS2 and CS3; 1 idle cycle after CS3; DRAM 16-bit, page mode with RAS down, 3-cycle column reads and writes, RCD 2, TPC 2.5, 9-bit multiplex; CBR refresh every 211 × φ/2 = 422 cycles |
| INTC | IPRA `DDCC`, IPRD `1010`, IPRE `0010`, IPRF `00DD`, IPRG `0001`, others 0; ICR 0 | IRQ0 (SCI4 lines 0/1) and IRQ1 (SCI4 line 3) at 13; IRQ2/IRQ3 (USB M37640) at 12; MTU0 TGI, MTU1 TGI, MTU3 TGI at 1; SCI0 and SCI1 at 13; CMT1 at 1 |
| MTU | TSTR (0/2/3: channels 0 and 1 only run), ch0 TCR/TIER/TSR/TGRA (TGRA rewritten in every interrupt: a moving compare), ch1 TCR `50`/TIOR `30`/TGRA, ch3 TCR/TIER/TGRA (set up, never started) | ch0 the periodic interrupt; ch1 counts external input (the dial?) |
| CMT | CMSTR, CMCSR0 (read 24 M times: busy-waits on CMF), CMCNT0, CMCOR0 `0DAB`, CMCSR1, CMCOR1 `1` | CMT0 polled as a delay timer; CMT1 interrupt |
| SCI0, SCI1 | SMR 0, BRR `1B` (31,250 baud at 28 MHz), SCR `70`, SSR, RDR; SCI1 is never polled after setup | MIDI IN A/B receive interrupts; TDR never written in this run (MIDI OUT not exercised by `dense`) |
| A/D (die A: two mid-speed units, `SH_ADC_MS`) | ADCSR (byte and word), data registers FFFF8400, 8404, 8406, 8408, 840C | AN0/AN2 input levels, AN4 USB host select, AN6 battery; S-MU2000 `doc/upstream.md` #28 fixed SCAN mode in this unit: the HDL follows S-MU2000's version |
| Ports / PFC | port A DR/IOR (reads: SmartMedia lines, dial phases PA16/PA17), port E DR/IOR (the LCD bus: 317 K byte RMWs), PFC PACRH/PACRL/PBCR/PECR | |
| Cache | CCR (FFFF8740) written 0 twice | cache off: every instruction fetch goes to CS0 with its waits |
| Not touched | DMAC, DTC, WDT, UBC, POE, MTU ch2/ch4, ISR | not built |

Board devices touched: C80000 (LED latch 1, key rows, 1,476 reads), E00000 (LED latch 2), D80000 (contrast),
E80000 (DIT2 digital out: 464 writes), D00000 (SmartMedia control, 3 writes), F00000-F00020 (SCI4: setup, then
F00018-F0001A polled about 3,000 times), 809FF2/809FF4 (`FFFF` written twice each: inside CS2 but
outside both SWP30 windows, ignored by S-MU2000), the SWP30 windows. **IRQ2 from the USB chip must keep
coming even with no USB:** S-MU2000 raises it every `USB_BYTE_CYCLES` because the firmware sends one
byte per IRQ2 and hangs at 0x437A0 when its USB transmit ring is full (`mu2000.cpp`, `usb_step`).

**srg320's SH7034 units against the SH7043** (`modules/srg320-sh/SH7034/`, Saturn's CD-block CPU):

| SH7043 unit | srg320 | Verdict |
|---|---|---|
| SCI0/1 | `SCI.sv` (SMR, BRR, SCR, TDR, SSR, RDR, same layout and bits; bit-level TXD/RXD, baud from CLK4/16/64 enables) | adapt: the register window is fixed at 5FFFEC0 + 8N inside the module (a local copy with a base parameter), and its baud phase (a free-running prescaler) must equal the reference's |
| INTC | `INTC.sv` (IPRA-E, ICR, the SH7034's vector table) | adapt: IPRA-H, the SH7043 sources and vectors (manual table 6.3), ISR |
| MTU (5 ch, TGRA-D, TSYR, buffer modes) | `ITU.sv` (the SH7034 ITU: GRA/GRB, different registers) | write (channels 0, 1, 3 only), in the ITU's style |
| CMT | none | write |
| A/D (die A, 2 × 4 ch, SCAN) | none | write |
| BSC (32/16/8-bit areas, CS extension, idle cycles, DRAM page mode with RAS down, CBR refresh) | `BSC.sv` (Saturn's 16-bit-only SH7034 bus; 8-bit paths commented out) | write: the T1/Tw/T2 state machine on CE edges is the pattern |
| PFC, ports A and E | `PFC.sv` (SH7034 PA/PB/PC registers) | write (plain registers; the firmware's reads are board inputs) |
| DMAC, WDT, UBC | `DMAC.sv`, `WDT.sv`, `UBC.sv` | not needed (the firmware never touches them) |

**Bus timing from the manual** (Renesas REJ09B0044-0600O, SH7040-SH7045 Group Hardware Manual
Rev. 6.00, section 10): ordinary space is 2 states (T1, T2) plus WCR1 waits; CS assert extension adds
Th before and Tf after; IWn idle cycles follow a CSn read when the next access is to another area or
is a write; a long access to a narrower bus is several bus cycles that are not released; on-chip
peripherals take 2 cycles (SCI, MTU, INTC, PFC, ports, CMT, A/D) or 3 (UBC, WDT, DMAC, DTC, cache)
(table 10.6); DRAM: Tp (+Tpw with TPC = 1), Tr (+Trw with RCD = 1), Tc1, Tcw per DWR/DWW, Tc2; in
page mode with RAS down a same-row access is Tc1/Tcw/Tc2 only, even after an access to another area;
CBR refresh takes the bus (TRp, TRr1, TRr2, TRc, TRc). With the firmware's settings that is: CS0 32-bit
instruction fetch 4 cycles (2 instructions); CS1 work RAM 4 cycles a word, 8 a long; CS2 (SWP30) 7 a
word (2 + 3 + Th + Tf), plus S-MU2000's 440-cycle stall on master writes; CS3 6 a byte (2 + 2 + Th + Tf)
then 1 idle after a read; DRAM 3 cycles on a row hit, 7 on a miss.

**Reference timing: co-simulation instead of a C++ pipeline model (Y2 decision).** The Y1 model
runs behind S-MU2000's interpreter (it needs the next instructions' PCs for branch targets), and the
interpreter executes a whole instruction at once. So the model cannot give the cycle of each peripheral
read inside an instruction, or the instruction at which the core accepts an interrupt, without
suspending the interpreter mid-instruction. Instead the reference runs srg320's core itself:
`sim/sh2_cosim.sv` (SH_core + SH7604_MULT, Verilated) replaces S-MU2000's interpreter when
`MU2000_COSIM=1` (`ref/sh2_cosim.cpp`, patch 0004, built by `ref/build.sh` into `build-cosim/`). One
loop step is one CPU cycle; a bus request is held for its cost from the bus-timing model below and the
device is read or written on the cycle it completes; S-MU2000's INTC gives the request (level above the
core's mask, as srg320's SH7034 INTC does) and is told when the core's vector-read step reaches MA
(INT_ACK). So S-MU2000's peripherals, its 440-cycle SWP30 stall and the SWP30 sample boundary all run on
the core's own cycles, and the peripheral HDL of Y2 is gated against S-MU2000's C++ peripherals as U2
was against MAME's for the MU50. The Y1 pipeline model stays as the instruction-level timing check.

**Bus-timing model (`ref/sh2_cosim.cpp`, `bus_timing`)** from the manual's section 10 and the BSC
registers the firmware writes: on-chip RAM 1 cycle; on-chip peripherals 2 or 3 cycles per bus-width
access (table 10.6; the SCI is 8-bit, the rest 16-bit); CS0-CS3 `n × (2 + Wn + 2·SWn)` for `n` bus
cycles of the area's width, plus IW3 idle cycles after a CS3 read when the next external access is to
another area or is a write; DRAM `Tp(+Tpw) + Tr(+Trw) + column` on a row miss and `column` on a hit
(page mode, RAS down keeps the row across other areas); CBR refresh every `CKS divisor × (RTCOR + 1)`
cycles from the last refresh-timer write, `4 + TRAS` cycles that take the external bus and close the
DRAM row; an access that finds the bus busy (refresh) starts when it is free. Not modelled: the WAIT
pin (no device drives it in S-MU2000), DMAC and DTC bus cycles (unused), half-cycle RAS/CAS edges
(TPC = 2.5 counted as 2 cycles: Tp + Tpw).

**Virtual time on the MiSTer (Y5 design note):** virtual time is the count of CE pulses. srg320's
`EN` freezes the core (every register stage is `EN && CE`) but also switches the register file's read
port to the debug port, and the register file's second write port is latched on CE regardless of EN
and written in the next clock only if EN is high (`SH_regfile.sv`): dropping EN right after a CE loses
that write. So FPGA-side latency (a DDR3 cache miss for the program ROM, the wave cache) must not use EN:
it withholds the next CE pulse (CE at most every other clock, as now), and the peripherals and the
SWP30's sample counter advance on the same CE. Architectural waits (the bus-timing model) are BUS_WAIT
cycles, which do count.

**Real-hardware items from Y2 (the gate follows the reference):** the CMT sets CMF at the match on the
chip (manual section 17), the reference only when it next catches up, so a CMCSR write between a
match and the next catch-up loses that match's flag in the reference; S-MU2000's INTC latches an
on-chip source as pending and clears it when the interrupt is taken, where the chip's request is the
level of the source's flag (CMF and CMIE for the CMT). The reference's MTU TSR write is `tsr = (data & 0x80) | (tsr & ~data & 0x7f)` (writing 1 clears a flag;
the chip clears on writing 0 after reading 1), so the firmware's write of `C0` after reading `C1` leaves
TGFA set in the reference. Neither of the first two shows in the firmware runs so far.

**Other findings:** CCR (FFFF8740, the 1 KB cache) is written `0000` twice, its reset value: the cache
stays off and the 4 KB on-chip RAM is all RAM; S-MU2000 does not map CCR or the cache arrays, so there
is no difference to record. The DTC (FFFF8700-870B) is never touched and S-MU2000 does not model it.
The A/D is the die-A pair of mid-speed units (`SH_ADC_MS`, 4 channels each, interrupts 136/137, data at
FFFF8400-840F, ADCSR FFFF8410/8411), which the firmware reads byte- and word-wide; S-MU2000's SCAN-mode
fix (`doc/upstream.md` #28) is part of the gate.

### Slave SWP30 MEG: does the firmware use it? [OBS, 2026-11-28]

Question: can the HDL leave the slave chip's MEG out (a fixed or empty program) and stay
bit-exact? Method (`tools/slave_meg/`, local, needs the ROMs): each case is rendered by the patched
reference with the Y0 log (`--boot 8`), split per chip, and the slave's stimulus is replayed on the
reference SWP30 twice, with and without every MEG write (program, map, constants, offsets, LFO,
reverb RAM). Compared: the slave's 98 outputs every sample (voices, MELO 0-15, MEG sends, DAC)
and its register reads.

- **The firmware programs the slave's MEG in every case.** Boot: 3,850 program, 969 constant,
  224 offset, 49 LFO, 8 map and 15 reverb-RAM writes (master: 3,402 / 1,045 / 268 / 38 / 8 / 14).
  After each XG reset the slave gets the same 2,310 program writes (62 of S-MU2000's 63 cases;
  `midreset`, with three resets, gets 6,930) with the same values in every case: a fixed program
  (439 distinct program words, 76 constant values, one offset value). No MEG reads.
- **S-MU2000's 63 cases plus `sx_sysfx`** (96 held voices, reverb/chorus/variation types
  changed, variation as a system effect, sends at 127): the slave's outputs and reads are
  **identical without its MEG** in all 64. Only `calshort` and `sx_sysfx` put voices on the
  slave (979,275 and 1,408,090 nonzero MELO values); their MEG sends stay 0. So reverb, chorus and
  system variation run on the master only.
- **Insertion effects on parts whose voices reach the slave: the slave's MEG is used.** The slave
  then gets extra program writes (3,080 for insertion blocks 1-2, 3,850 for blocks 3-4, 4,620 for
  all four plus variation as insertion, against 2,310), its MEG sends are nonzero, and without its
  MEG its MELO 0-3 differ from the first notes on:

  | Case (96 held voices) | Slave MEG sends nonzero | Without the slave MEG |
  |---|---|---|
  | `sx_ins12`: insertion blocks 1-2 on parts 16, 15 | 349,128 | differs from sample 420,778 |
  | `sx_ins12_low`: blocks 1-2 on parts 1, 2 | 323,348 | differs from sample 415,075 |
  | `sx_ins34`: blocks 3-4 on parts 16, 15 | 696,861 | differs from sample 420,808 |
  | `sx_ins_a`: blocks 1-4 + variation as insertion, port A | 897,417 | differs from sample 419,883 |
  | `sx_ins_b`: the same on port B parts | 882,526 | differs from sample 417,303 |

  `ins2` (variation as insertion and block 1 on parts 1-2, two voices) stays on the master and is
  identical without the slave MEG.
- **Inferred:** the firmware runs each active insertion effect on both chips, each for the voices
  it holds. The slave MEG can be left out only if insertion effects are given up for voices beyond
  the first 64 (a difference from the reference in those cases), so it stays for exactness.
  Variation as insertion alone with spilled voices was not tested separately [UNK].

## Open questions

- **S-MU2000's two MEG paths differ** [OBS, Y3]: its debug path `meg_state::step()` (used only
  with `--trace-meg`) and `run_program()` (what it runs, and its JIT) differ in two places: a
  skip instruction inside a skipped range still writes t in `run_program`, not in `step`; and
  `step` keeps the skip target across samples (a device member), `run_program` starts each
  sample with none (a local). A target past 17Fh (a skip at 139h to 182h, say) then skips the
  start of the next sample in `step` only. The HDL follows `run_program`. For upstream.
- **Fit (Y3):** whether the SH-2, its peripherals and the SWP30 fit beside the framework on the
  DE10-Nano. If not, the fallback is the MU500 (one SWP30, 64 voices; MAME has no MU500 program
  ROM yet) or dropping the panel art.
- **Sampling RAM:** the firmware expects 4 MB [OBS, `doc/sampling-ram.md`]. With no audio input
  on the MiSTer, sampling cannot record; the RAM stays so the firmware boots and runs as on the
  reference. Loading samples (SmartMedia) is out of scope.
- **SCI4 and PLG:** the firmware needs SCI4's registers and interrupt to reach its main loop
  [OBS, `doc/design.md`]; the core has SCI4 with no boards.
- **Licence: GPL-2.0-or-later** (user, 2026-11-28), as the Saturn core. srg320 gave the user
  verbal approval to use the SH-2 core; it is widely reused across MiSTer cores. The repositories
  themselves carry no LICENSE file and the `rtl/SH` files no header; only the MiSTer template top
  (`Saturn.sv`) and `sys/` carry GPL-2.0-or-later [OBS]. `modules/srg320-sh/` records the source
  commit and the approval in its README. The parts written from S-MU2000 and MAME keep their
  BSD-3-Clause notices in `NOTICE` (compatible with GPL-2.0-or-later); `ref/` stays
  BSD-3-Clause.
- **MU50 side note:** S-MU2000's `doc/upstream.md` #19 reports that MAME's compressed-sample
  decoding (the step zeroed when a sample clamps, the division remainder dropped) differs from
  the real chip, and its version matches 70,000 samples of a real SWP00 capture. MAME's
  `swp00.cpp` still has the old form, so the MU50 core does too. Separate from this iteration.
