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
- **Upstream changes:** S-MU2000 is one person's project and still changing (last push
  2026-11-11). Moving the pin is a deliberate step: rerun every gate, record the changed hashes.

## ROMs

Not on this machine yet (2026-11-28). Tests find them through `MU2000_ROM_DIR`, laid out the way
S-MU2000 reads them [OBS, README]:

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
- New CPU and sound HDL:
    - `cores/mu2000/hdl/sh2/` (SH-2 core and the SH7043 peripherals: INTC, MTU, CMT, SCI, A/D,
      ports, BSC, DMAC if the firmware uses it);
    - `cores/mu2000/hdl/swp30/` (AWM2, MEG, mixer, the MELI/MELO link between two chips).
  The MU128, MU500 and MU1000 use the same SH7043 and SWP30 [OBS, MAME `ymmu128.cpp`,
  `ymmu2000.cpp`]; the MU100 uses one SWP30 with an H8S/2655. `swp30/` moves to `modules/` when
  a second core needs it.
- SH-2 core: generated from the reference's `sh.cpp` / `sh2.cpp` by a tool like
  `cores/mu50/tools/h8h_gen.py`, so traces and cycle counts match by construction.
- **Existing SH-2 HDL** (checked 2026-11-28): srg320's `SH_core.sv` (857 lines, `VER` 0 = SH-1,
  1 = SH-2), used by `MiSTer-devel/Saturn_MiSTer` (with SH7604 and SH7034 peripheral sets),
  `S32X_MiSTer` and `Arcade-PsikyoSH2_MiSTer`, and in srg320's own `SH` repository [OBS]. Not the base here:
    - **Timing:** it is a five-stage pipeline with load-use and bus-wait stalls (`IF_STALL`,
      `ID_STALL`, `EX_STALL`, `MAWB_STALL`, `BUS_WAIT`) [OBS]. The reference counts fixed cycles
      per instruction in `sh.cpp` (33 `icount` decrements) [OBS]. Lockstep needs the reference's
      counts; the pipeline's would move SWP30 writes between samples [INF].
    - **Peripherals:** the SH7043's are the SH7040 series' (MTU, CMT, A/D, its INTC); the
      Saturn core has the SH7604's (FRT, DIVU, cache) and the SH7034's (ITU, PFC) [OBS].
    - **Licence:** no LICENSE file in any of these repositories and no header in the `rtl/SH`
      files; only the MiSTer template top (`Saturn.sv`) and `sys/` carry the GPL-2.0-or-later
      header [OBS]. Using it would need srg320's statement of terms, and GPL terms would make this
      core GPL rather than MIT.
  Fallback if the generated core misses size or timing: adapt `SH_core.sv` and change the
  reference's cycle counts to the pipeline's, after srg320 confirms the terms. Its instruction
  decode (`SH_pkg.sv`, `SH opcodes.xlsx`) is a cross-check for Y1 either way.
- From synthframe and the MU50: `midi_rx`, `midi_tx`, `audio_fifo`, `nvsave` (256 KB work RAM),
  `mem_ddr3` / `mem_arb`, `synthframe_hd44780` with the B04 ROM, the MU50's mulcd LCD drawing,
  `synthframe_panel_art` with MAME's `mu2000.lay` (CC0-1.0).

## Size [INF, to be checked by the first builds]

| Part | Estimate |
|---|---|
| External memory | 32 MB wave ROM, 4 MB program ROM, 4 MB sampling RAM, 2 × 512 KB reverb RAM, 512 KB DRAM, 256 KB work RAM. Reverb RAM and DRAM alone exceed the DE10-Nano's block RAM (about 700 KB in all), so all of these are in DDR3 or SDRAM, behind caches |
| Memory bandwidth | about 4× the MU50: 128 voices of wave reads and two MEGs' reverb RAM traffic per sample. Y0 measures accesses per sample from the traces; Y3 decides between DDR3 only (the MU50's cache and prefetch) and wave ROM in SDRAM (needs a 64 MB or larger module; 32 MB leaves no room) |
| Logic | the DE10-Nano has 41,910 ALMs. The MU50 is 29,649, of which the H8 CPU and peripherals were 12,456 and the SWP00 5,066 alone, leaving about 12,000 for the framework. The SH-2 with its peripherals and one SWP30 datapath shared by both chips must fit in about 29,000. Two SWP30 instances probably do not fit |
| Clock | at 50 MHz a sample is 1,133 clocks. One datapath for both chips must do 128 voices and 2 × 384 MEG steps in that; the real chips spend 768 cycles each. Y3 measures it; options are a higher datapath clock or a wider MEG step |

## Milestones

| # | Milestone | Gate |
|---|---|---|
| Y0 | Reference | Patched S-MU2000 logs, per instruction, PC, opcode, registers, SR and cycle count; every bus access with its cycle; every SWP30 register access with chip, sample index and cycle; per-sample master and slave outputs and the MELI/MELO values. A test-ROM mode runs a generated program on the same machine. Same output on two runs. With the ROMs: S-MU2000's own `tests/*.json` hashes reproduced; a MIDI corpus rendered to hashes; accesses per sample counted for the size table |
| Y1 | SH-2 instruction set | Generated test ROMs covering every SH-2 opcode the reference implements give traces identical to the reference: registers, SR, MACH/MACL, memory writes, cycle counts, delay slots |
| Y2 | SH7043 peripherals and board | INTC, MTU, CMT, SCI0/1, A/D, ports, BSC, SCI4, the HD44780 busy flag, keys and LEDs. Random programs exercising them identical to the reference; then the firmware from power-on identical through boot and the first screen |
| Y3 | SWP30 | Fed generated register streams and random wave data, the HDL gives the reference's samples: AWM2 first, then the MEG and the mixer, then two chips with MELI/MELO. Then replayed `--trace-swp` logs of the corpus. Measures size, clocks per sample and memory accesses |
| Y4 | System bench | CPU + two SWP30s + LCD + keys + MIDI A/B from power-on: every corpus hash identical to the reference; LCD and LEDs identical |
| Y5 | MiSTer | Windows build meets timing; on the MiSTer: boots to the play screen, plays MIDI from MidiLink with no underrun at 128 voices, panel keys and dial work, the work RAM survives a reload, MIDI out matches the reference |

Y1 and Y3 run in parallel, as U1 and U3 did for the MU50: they share nothing but the bench.

## Open questions

- **Fit (Y3):** whether the SH-2, its peripherals and the SWP30 fit beside the framework on the
  DE10-Nano. If not, the fallback is the MU500 (one SWP30, 64 voices; MAME has no MU500 program
  ROM yet) or dropping the panel art.
- **Sampling RAM:** the firmware expects 4 MB [OBS, `doc/sampling-ram.md`]. With no audio input
  on the MiSTer, sampling cannot record; the RAM stays so the firmware boots and runs as on the
  reference. Loading samples (SmartMedia) is out of scope.
- **SCI4 and PLG:** the firmware needs SCI4's registers and interrupt to reach its main loop
  [OBS, `doc/design.md`]; the core has SCI4 with no boards.
- **Licence (default, following the MU50):** MIT. The core is written from BSD-3-Clause sources
  (S-MU2000, and MAME through it), so `NOTICE` keeps both notices and names the authors;
  `ref/` stays BSD-3-Clause.
- **MU50 side note:** S-MU2000's `doc/upstream.md` #19 reports that MAME's compressed-sample
  decoding (the step zeroed when a sample clamps, the division remainder dropped) differs from
  the real chip, and its version matches 70,000 samples of a real SWP00 capture. MAME's
  `swp00.cpp` still has the old form, so the MU50 core does too. Separate from this iteration.
