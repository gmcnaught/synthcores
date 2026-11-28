# modules/srg320-sh

srg320's Hitachi SH-1 / SH-2 CPU core and the SH7034 and SH7604 on-chip peripherals, as used by
the MiSTer Saturn, 32X and Psikyo SH-2 cores. The MU2000 core (`cores/mu2000`, SH7043) uses the
CPU core (`core/`, `VER` = 1) and the SH-2 multiplier (`SH7604/MULT.sv`), and reuses SH7034
peripherals where the SH7043's registers match (`cores/mu2000/docs/plan.md`).

| Directory | Contents |
|---|---|
| `core/` | `SH_core` (five-stage pipeline; parameter `VER` 0 = SH-1, 1 = SH-2), decode tables (`SH_pkg.sv`), register file, memory helpers |
| `SH7034/` | SH7034 (SH-1) peripherals: BSC, DMAC, INTC, ITU, PFC, SCI, UBC, WDT, multiplier, on-chip RAM/ROM |
| `SH7604/` | SH7604 (SH-2) peripherals: BSC, cache, DIVU, DMAC, FRT, INTC, SCI, UBC, WDT, multiplier |

- **Source:** `MiSTer-devel/Saturn_MiSTer` at `964714a0655ca10321c735da2dfb7d828d9966e0`
  (2026-11-04), directory `rtl/SH`, copied unchanged except `SH opcodes.xlsx` (srg320's opcode
  table; binary files fail the no-ROM hygiene check, so it stays upstream). `core/` is identical to
  `MiSTer-devel/Arcade-PsikyoSH2_MiSTer`'s; `S32X_MiSTer` and `srg320/SH` have older versions.
- **Author:** srg320 (https://github.com/srg320).
- **Licence:** GPL-2.0-or-later (`LICENSE`), as the Saturn core. The source repositories carry no
  LICENSE file and these files no header; the Saturn core's top level and `sys/` are
  GPL-2.0-or-later. srg320 approved this use (verbally, to the repository owner, 2026-11-28).
- **Changes:** none in this directory. Changes the MU2000 needs live in `cores/mu2000/hdl/sh2/`.
  Fixes that are not MU2000-specific are sent to srg320 and copied here only from upstream, with
  the new source commit recorded above.
