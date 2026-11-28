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
| Logic | the DE10-Nano has 41,910 ALMs and 112 DSP blocks. Measured (Quartus 17, standalone, 5CSEBA6, 2026-11-28; `sim/syn/`): one SWP30 with the MEG 13,847 ALMs of which 706 hold virtual pins, so about 13,140 (the MEG 3,829), 12,865 registers, 64 M10K, 37 DSP. srg320's SH-2 core with the SH7604 multiplier 1,813 ALMs, 981 registers, 3 DSP. **Total estimate** [INF]: two SWP30 instances about 26,300 ALMs, 74 DSP, 128 M10K; the SH-2 1,800; the SH7043 peripherals the firmware uses (INTC, MTU 0/1/3, CMT, SCI0/1, the A/D pair, ports, BSC) and the board's (SCI4, LCD, keys) 4,000-8,000 by the MU50's H8/3003 peripherals (7,350); the MU50's framework about 12,000 ALMs and 60 DSP. That is about 44,000-48,000 ALMs and 137 DSP: **two full instances do not fit**, by 5-15% in ALMs and about 25 DSP. In order of cost: cut CPU logic the firmware never uses (user, 2026-11-28; the Y1/Y2 coverage decides), share the SWP30's AWM2 datapath between the two chips (saves about 9,300 ALMs and 25 DSP; needs about 1,520 clocks a sample, at least 67 MHz, or the overlap below), share the MEG datapath (saves about 3,800 ALMs and 12 DSP; 768 steps a sample), trim the framework (the panel art's scaler and DSP use). Sine table: 64 KB, one copy for both chips (52 M10K as block RAM with a port each, or 24 reads a sample a chip from DDR3) |
| Clock | at 50 MHz a sample is 1,133 clocks. Measured: one SWP30's AWM2 + mixer does 64 sounding voices with both filters on in 752-760 clocks a sample (the dense worst case) and the chip meets 50 MHz with the MEG (worst setup slack +0.80 ns, Fmax 52.1 MHz at the slow -40 C corner). The MEG adds 419 clocks a sample run after the mixer: about 1,180 in the dense worst case, **over the 1,133**. Next: run the MEG of sample n beside the voices of sample n + 1 (the reference allows it: the MEG reads the sends of sample n and its outputs are first used by the mixer and the DAC of sample n + 1). The interlocks: the random seed (the voices' draws, LFO random steps and key-ons, wait for the MEG's), the CPU's MEG register writes (wait for the MEG), the mixer's MEG inputs 40-4F and the DAC pair (taken after the MEG ends). A sample is then about max(760, 419 + waits). The reverb RAM: a read lands two steps after its request and the firmware uses most at once, so at DDR3 latency (12-30 clocks) the MEG grows to 687-1,171 clocks a sample (`effects`); reads whose address does not use an index register are known at the start of a sample (offset minus the sample counter), so they are fetched ahead with store forwarding as the MU50's `swp00_meg.sv` does, and only indexed reads (chorus, flanger) wait. **Chosen for now: one instance a chip, both at 50 MHz**; the shared datapath stays the fallback if the logic does not fit (Logic row) |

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
| Y3 | First slice done: AWM2 and mixer, MEG not yet. `ref/swp30/` is S-MU2000's `swp30.cpp/.h` and `mamecompat.h` at the pin, copied by `tools/swp30_ref_extract.py` (C++ effects mode, save states and MEG JIT cut by exact text; the interpreter runs; bench counters added). `hdl/swp30/swp30.sv` + `swp30_pkg.sv` + generated `swp30_tables.svh` (`tools/swp30_tables.py`): one voice at a time through the pitch EG, streaming (8/12/16-bit and compressed, scaling, loops and loop adjust, one-shot end and release, backwards, finetune), interpolation, both filter stages with glides, the IIR pair, envelope, volume, LFO (all four types, the chip's random sequence), then the 96-input mixer; register reads, key-on masks, internal ports 0/4/6. The MEG is taken as an empty program (the reference's state until the CPU loads one): m20-m2F hold the previous sample's sends, the DAC outputs stay 0. Gate (`sim/swp30_bench`, `--vcheck`): every sample's 64 voice outputs and 32 mixer outputs, every read, the wave words read and every voice record after every sample equal to the reference. `tools/swp30_stimgen.py` seeds 1-9 (0.25-1 s, 362,025 samples), and seeds 101-102 on the real 32 MB wave ROM (local, not committed): identical. Coverage (seed 2): every format x scale x compression mode, backwards, one-shot ends, all 16 modes of both filters, gliding, LFO types 0-3, pitch EG moving, all envelope stages. CI (`tests/ci.sh`): seeds 11-14, 0.5 s each, with stimulus and reference-output hashes pinned in `tests/y3/expected.txt` **Second step (throughput, 2026-11-28):** `hdl/swp30/swp30.sv` restructured into overlapped stages in voice order: F1 requests each voice's wave words one a clock ahead of the others (the words of a voice are contiguous: one burst), F2 assembles them (8/12/16-bit extract and scaling; compressed decode a byte a clock), P prepares the next voice's record (pitch EG, LFO values, pitch sum, interpolation and pitch tables) while C runs the current one, C runs one voice in 6-12 clocks (2-4 when silent), M adds to the mixer sums (4 outputs a clock, terms then sums) and takes the 32 MEG/MELI inputs while it is idle between voices. Arithmetic unchanged: every gate above still identical (seeds 1-9 at 0.5 s, 198,450 samples; CI seeds 11-14; real-ROM seeds 101-102 and a dense real-ROM case), plus `swp30_stimgen.py --dense` (all 64 voices sounding, both filters on, routed to every output; formats 1, 0123 and 3) and wave latencies of 2, 20, 40 and 60 clocks. Standalone Quartus 17 fits: `sim/syn/winbuild_syn.sh swp30_syn` and `sh2_syn` (Size table) **Third step (MEG and two chips, 2026-11-28):** `hdl/swp30/swp30_meg.sv`, the effects DSP as S-MU2000's `meg_state::run_program` runs it, one step a clock in a lockstep pipeline (fetch; m/r read; operands with the forward from the step three ahead, both multiplier products; branch/skip, ALU, flags, t; the reference's delayed index, memory and t slots, the m/r writes with the random draws, the reverb RAM access). m and r in RAM (64 x 32, 128 x 32), the program and constants in five 384 x 16 RAMs, offsets 128 x 16; the 24 LFO values made before each run from the sine table (st port); reverb RAM on an in-order request port (rv) shared with the CPU's reverb RAM registers and region clears; the run follows the mixer (sample_step, then the program) and hands the random seed back. Register map: constants, offsets, LFOs, commit, program address and data, map, region enable and clear, reverb RAM address and data. **Gate** (`sim/swp30_bench --vcheck`; the reference with its quiet-region skipping off, `SMU2000_MEG_SKIP=0`): every sample's voice and mixer outputs, DAC pair and reads, and after every sample m, r, t, p, the flags, both index registers, the memory write value and the LFO counters (the reference's three pending writes applied), the reverb RAM every 4,096 samples and at the end. `swp30_stimgen.py --meg` (random instructions over every field, constants, offsets, LFOs, maps, region enables and clears, CPU reverb RAM accesses, program rewrites while running, reads of every MEG register): seeds 1-9 and 20-107, 97 seeds, 1,062,810 samples, at reverb RAM latencies 2, 7, 20 and 40 clocks with and without refused requests: **identical**. Bugs found on the way: the program word select bit, the m/r RAM written a clock late (a hole in the forward), the skip target kept across samples (`run_program`'s is local), the ALU at 48 bits (seed 42: a product plus a register shifted by 15 then by 4 needs 54). **Firmware** (`tools/y0log_to_stim.py` splits a Y0 log into one stimulus per chip, MELI from the other chip's logged MELO; real wave ROM and sine table, reverb RAM latency 12): S-MU2000's `effects`, `fxchange`, `lofi`, `drumrev` and `dense` cases (`--boot 8`, 573,300-793,800 samples each), both chips: **identical** on every sample (voices, mixer outputs, DAC pair, the 1,024-135,080 reads of each run, the reverb RAM at the end; `effects` master also with `--vcheck`, every voice record and the MEG state after every sample): 10 runs, 6,623,820 chip-samples. The single-chip reference replays reproduce the logged DAC pairs on every sample (`effects`, `dense`). S-MU2000 with its quiet-region skipping on (its default) gives the same WAV as with it off on `effects` and `fxchange`. Local script: `tests/y3_fw_check.sh` (needs `MU2000_ROM_DIR`). In these five cases the slave plays no sound (its MELO is zero throughout). **Two chips** (`sim/swp30_pair_bench`, MELI from the other HDL chip's MELO of the previous sample, clamped to +-2^26, as `mu2000::run_sample`): a firmware case with 16 parts of held six-note chords (`spill`, voices on the slave; 485,100 samples, 115,331 with nonzero slave MELO): both chips' DAC pairs and MELO identical to the log on every sample. CI: seeds 61 (MEG) and 62 (MEG, reverb latency 20, refused requests) in `tests/y3/expected.txt` |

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
| Reverb RAM latency (MEG) | a read lands two steps after its request and the step that uses it (an m write from the read port) waits for it. S-MU2000's `effects` (Hall 1, chorus, variation; master, 37.5 accesses a sample): MEG 419 clocks a sample at latency 2, mean 687 / max 918 at 12, mean 1,171 / max 1,818 at 30. The firmware's programs use most reads right away, so DDR3 latency must be hidden: see the Clock row of the Size table |
| Reverb RAM traffic | the firmware's programs: master 33-44 accesses a sample (mean, five cases), slave about 1 (it runs no effect in these cases); a region clear at an effect change writes up to 128 K words (229,376 at boot), one a clock here: 4.6 ms at 50 MHz, a stall the MiSTer's audio FIFO must cover or the clear must run behind the region's disable |
| Fit (one chip with the MEG) | Quartus 17, 5CSEBA6, all pins virtual: 13,847 ALMs (706 of them hold virtual pins: about 13,140), 12,865 registers, 64 M10K (158,604 bits), 37 DSP; the MEG alone 3,829 ALMs, 12 DSP, 8 M10K (program and constants 5 x 512 x 16, m, r, offsets). Setup slack at 50 MHz +1.11 ns (slow 100 C) / +0.80 ns (slow -40 C), Fmax 52.9 / 52.1 MHz; the worst paths are still the voices' interpolation into `s1`. The first build had the program RAM as flip-flops (384 deep: Quartus 17 infers block RAM here only for a full address range; 30,028 ALMs) and a -8.0 ns path from the random seed through two LCG steps into the r RAM's write data (now the next two seeds are kept in registers) |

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
  changes S-MU2000's own hashes (Y2/Y4).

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
