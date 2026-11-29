#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Standalone Quartus 17 build of one MU2000 block (sim/syn/PROJECT.qsf: swp30_syn or sh2_syn) on
# the Windows build host (WINBUILD, default "winbuild"; see scripts/build-hosts/winbuild.sh), as
# the MT-32's sim/sound/syn/winbuild_sound.sh. Reports come back to OUTDIR (default
# out/syn/<id>); prints the fit summary, the slacks at 50 MHz and the Fmax summary. Exits
# non-zero on a failed compile or negative setup/hold slack.
#   sim/syn/winbuild_syn.sh PROJECT [OUTDIR]
set -euo pipefail
PROJ=${1:?usage: winbuild_syn.sh swp30_syn|sh2_syn [OUTDIR]}
CORE="$(cd "$(dirname "$0")/../.." && pwd)"
ROOT="$(cd "$CORE/../.." && pwd)"
HOST=${WINBUILD:-winbuild}
ID=$(date +%Y%m%d-%H%M%S)-$PROJ-$$
OUT=${2:-$CORE/out/syn/$ID}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$OUT"
SSH=(ssh -o BatchMode=yes -o ControlPath=none "$HOST")
(cd "$ROOT" && COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TMP/src.tgz" cores/mu2000/hdl cores/mu2000/sim/syn modules/srg320-sh modules/synthframe/hdl/panel)
cat > "$TMP/remote.sh" <<REMOTE
set -u
W=/c/synthbuild/$ID
mkdir -p "\$W" && cd "\$W" && tar -xzf /c/synthbuild/$ID-src.tgz && rm -f /c/synthbuild/$ID-src.tgz
cd cores/mu2000/sim/syn
Q=/c/intelFPGA_lite/17.0/quartus/bin64
s=0
"\$Q/quartus_map" $PROJ > map.log 2>&1 || s=1
[ \$s = 0 ] && { "\$Q/quartus_fit" $PROJ > fit.log 2>&1 || s=2; }
[ \$s = 0 ] && { "\$Q/quartus_sta" $PROJ > sta.log 2>&1 || s=3; }
[ \$s = 0 ] && "\$Q/quartus_sta" -t sta_paths.tcl $PROJ > sta_paths.log 2>&1
echo \$s > status
tar -czf /c/synthbuild/$ID-out.tgz status map.log fit.log sta.log output_files/*.rpt output_files/*.summary 2>/dev/null
cd /c/synthbuild && rm -rf "\$W"
REMOTE
echo "winbuild_syn $ID -> $HOST"
"${SSH[@]}" "New-Item -ItemType Directory -Force -Path C:\\synthbuild | Out-Null"
scp -q -o ControlPath=none "$TMP/src.tgz" "$HOST:C:/synthbuild/$ID-src.tgz"
scp -q -o ControlPath=none "$TMP/remote.sh" "$HOST:C:/synthbuild/$ID-remote.sh"
start=$(date +%s)
"${SSH[@]}" "& 'C:\\Program Files\\Git\\bin\\bash.exe' /c/synthbuild/$ID-remote.sh; Remove-Item C:\\synthbuild\\$ID-remote.sh" || true
scp -q -o ControlPath=none "$HOST:C:/synthbuild/$ID-out.tgz" "$TMP/out.tgz" && "${SSH[@]}" "Remove-Item C:\\synthbuild\\$ID-out.tgz"
tar -xzf "$TMP/out.tgz" -C "$OUT"
status=$(tr -d '\r\n ' < "$OUT/status")
grep -hE "^Error" "$OUT"/map.log "$OUT"/fit.log 2>/dev/null | head -20 || true
grep -E "Logic utilization|Total registers|Total block memory bits|Total RAM Blocks|Total DSP" "$OUT/output_files/$PROJ.fit.summary" 2>/dev/null || true
grep -A1 -E "^Type.*(Setup|Hold)" "$OUT/output_files/$PROJ.sta.summary" 2>/dev/null | grep -v "^--" | paste - - |
    sed -E 's/Type *: //; s/[[:space:]]+Slack *: / slack /' || true
grep -A6 "Fmax Summary" "$OUT/output_files/$PROJ.sta.rpt" 2>/dev/null | grep -E "MHz" | head -4 || true
echo "winbuild_syn $ID: status $status after $(( $(date +%s) - start )) s; output in $OUT"
neg=$(grep -E "^Slack" "$OUT/output_files/$PROJ.sta.summary" 2>/dev/null | awk '$3 < 0' | wc -l | tr -d ' ')
[ "$status" = 0 ] && [ "${neg:-1}" = 0 ]
