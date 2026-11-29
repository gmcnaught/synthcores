#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Pick the CI jobs a change needs (tests.yml, job "changes").

    git diff --name-only BASE HEAD | scripts/ci_select.py          # a pull request
    scripts/ci_select.py --all                                     # push to main, manual run

Prints GitHub output lines:
    scripts=["cores/sc55/tests/ci.sh", ...]   the ci.sh scripts to run (JSON list)
    panel=true|false                          modules/synthframe/ver/panel/test_panel.py
    coverage=true|false                       scripts/coverage.sh

A script runs when a changed path starts with one of its prefixes (DEPS). A cores/X/tests/ci.sh
with no DEPS entry runs on a change under cores/X/ or modules/synthframe/. A change to a path in
ALL (this file, tests.yml, the setup action) runs everything.
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SF = "modules/synthframe/"
ROLAND = ["modules/roland/", "modules/nuked-sc55"]

ALL = [".github/workflows/tests.yml", ".github/actions/", "scripts/ci_select.py"]

# core -> path prefixes its cores/<core>/tests/ci.sh depends on (cfg/files.yaml, sim/, tests/)
DEPS = {
    "sc55": ["cores/sc55/", *ROLAND, SF],
    "jv880": ["cores/jv880/", "cores/sc55/", *ROLAND, SF],      # lockstep uses the SC-55 benches
    "cz101": ["cores/cz101/", SF],
    "mt32": ["cores/mt32/", "modules/nuked-mt32", SF],
    "mu50": ["cores/mu50/", SF],
    "mu2000": ["cores/mu2000/", "modules/srg320-sh"],
    "p2k": ["cores/p2k/", "cores/proteus/p2k/", "cores/proteus/tools/p2k_", SF],
    "proteus": ["cores/proteus/", SF],
    "synclavier": ["cores/synclavier/", SF],
}

# panel/run.sh builds these panels (and reads every cores/*/cfg/lint.vlt)
PANEL = [SF, "modules/roland/", "cores/sc55/hdl/", "cores/jv880/hdl/", "cores/cz101/hdl/",
         "cores/mt32/hdl/", "cores/p2k/hdl/", "cores/proteus/mister/rtl/"]
# scripts/coverage.sh: CZ-101 uPD933 bench, Proteus/1 sound bench
COVERAGE = ["scripts/coverage.sh", "cores/cz101/", "cores/proteus/", SF]


def scripts():
    return sorted(str(p.relative_to(ROOT)) for p in
                  [*ROOT.glob("cores/*/tests/ci.sh"), *ROOT.glob("modules/*/tests/ci.sh")])


def synthframe_prefixes():
    """modules/synthframe/tests/ci.sh: synthcore check, hdl-lint and counter-audit cover every
    core with a cfg/core.yaml (its cfg/, mister/ and hdl/), and P2K's RTL under cores/proteus."""
    p = [SF, "modules/roland/", "cores/proteus/p2k/rtl/"]
    for y in sorted(ROOT.glob("cores/*/cfg/core.yaml")):
        c = y.parent.parent.name
        p += [f"cores/{c}/cfg/", f"cores/{c}/mister/", f"cores/{c}/hdl/"]
    return p


def hit(changed, prefixes):
    return any(f.startswith(p) for f in changed for p in prefixes)


def select(changed, everything=False):
    everything = everything or hit(changed, ALL)
    run = []
    for s in scripts():
        parts = s.split("/")
        if everything:
            run.append(s)
        elif parts[0] == "modules":
            if hit(changed, synthframe_prefixes() if parts[1] == "synthframe" else [f"modules/{parts[1]}/"]):
                run.append(s)
        elif hit(changed, DEPS.get(parts[1], [f"cores/{parts[1]}/", SF])):
            run.append(s)
    return {
        "scripts": run,
        "panel": everything or hit(changed, PANEL) or any(f.endswith("/cfg/lint.vlt") for f in changed),
        "coverage": everything or hit(changed, COVERAGE),
    }


def main():
    everything = "--all" in sys.argv[1:]
    changed = [] if everything else [line.strip() for line in sys.stdin if line.strip()]
    r = select(changed, everything)
    print("scripts=" + json.dumps(r["scripts"], separators=(",", ":")))
    print("panel=" + str(r["panel"]).lower())
    print("coverage=" + str(r["coverage"]).lower())


if __name__ == "__main__":
    main()
