#!/usr/bin/env bash
# Cycle-by-cycle pin comparison of src/project.v against the Chisel-emitted
# TT tops (run `sbt "runMain viterbi.EmitTT"` in chisel/ first).
#   bash equiv/run_lockstep.sh [cycles] [seed]
# GEN_DIR / LOCKSTEP_BUILD override the input and scratch directories.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GEN="${GEN_DIR:-$HERE/../generated/tt}"
CYCLES=${1:-300000}
SEED=${2:-1}
BUILD="${LOCKSTEP_BUILD:-$HERE/../build/lockstep}"
mkdir -p "$BUILD"
SRCS="project.v viterbi_core.v branch_metric.v expected_bits.v ham2.v ham3.v acs_core.v pm_bank.v
      survivor_mem.v traceback_v2.v sym_unpacker_4x.v sym_unpacker_2x3.v bit_packer_8x.v"
status=0
# name K D G0 G1 (generators in decimal, as test/Makefile passes them)
while read -r name k d g0 g1; do
  out="$BUILD/$name.vvp"
  iverilog -g2012 -o "$out" -DCHISEL_TOP="tt_um_ashvin_viterbi_$name" -DK=$k -DD=$d -DG0=$g0 -DG1=$g1 \
    -DCYCLES=$CYCLES -DSEED=$SEED -I "$ROOT/src" \
    $(for f in $SRCS; do echo "$ROOT/src/$f"; done) "$GEN/tt_um_ashvin_viterbi_$name.sv" "$HERE/tb_lockstep.v"
  log=$(vvp -n "$out")
  echo "$log" | grep -E "LOCKSTEP|MISMATCH" || true
  echo "$log" | grep -q "mismatches=0 PASS" || status=1
done <<'EOF'
K7_D32_G171_133_W8 7 32 121 91
K5_D24_G23_35_W8 5 24 19 29
K7_D42_G171_133_W8 7 42 121 91
K3_D12_G7_5_W8 3 12 7 5
EOF
exit $status
