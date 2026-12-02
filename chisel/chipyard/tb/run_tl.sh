#!/usr/bin/env bash
# Elaborates ViterbiTLHarness (needs ROCKETCHIP_SRC, see ../build.sbt) and
# runs the TileLink register-map test in iverilog.
#   bash chipyard/tb/run_tl.sh [outDir]
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-${VITERBI_BUILD_DIR:-$HERE/../build}/tl-harness}"
mkdir -p "$OUT"
(cd "$HERE/.." && sbt "runMain viterbi.chipyard.ElaborateViterbiTL $OUT")
iverilog -g2012 -o "$OUT/tb.vvp" "$OUT/ViterbiTLHarness.sv" "$HERE/tb_viterbi_tl.v"
(cd "$OUT" && vvp -n tb.vvp) | tee "$OUT/tb.log" | grep -E "INFO|symbols|PASS|FAIL"
grep -q "^PASS" "$OUT/tb.log"
