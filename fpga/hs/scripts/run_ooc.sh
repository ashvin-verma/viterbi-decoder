#!/bin/bash
# usage (Git Bash): run_ooc.sh <tag> <top> <period_ns> "<generics>" <rtl files relative to fpga/hs> ...
# Runs Vivado out of context in D:/viterbi-ci/v2/fpga/runs/<tag>. One Vivado at a time.
set -e
TAG=$1; TOP=$2; PER=$3; GEN=$4; shift 4
[[ "$TAG" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "bad tag"; exit 1; }
HS=$(cd "$(dirname "$0")/.." && pwd -W | sed 's|\\|/|g')
OUT=D:/viterbi-ci/v2/fpga/runs/$TAG
FREE=$(powershell -NoProfile -Command "[int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory/1MB)")
if [ "$FREE" -lt 5 ]; then echo "only $FREE GB free, not starting Vivado"; exit 3; fi
if tasklist 2>/dev/null | grep -qi '^vivado.exe'; then echo "a Vivado is already running"; exit 4; fi
FILES=""; for f in "$@"; do FILES="$FILES $HS/$f"; done
mkdir -p "$OUT"
export OOC_GENERICS="$GEN"
D:/Xilinx/Vivado/2024.2/bin/vivado.bat -mode batch -nojournal -log "$OUT/vivado.log" -source "$HS/scripts/ooc.tcl" \
   -tclargs "$OUT" "$TOP" "$PER" $FILES > "$OUT/stdout.log" 2>&1 || { echo "VIVADO FAILED"; grep -E "^ERROR" "$OUT/vivado.log" | head -20; exit 1; }
cat "$OUT/summary.txt"
