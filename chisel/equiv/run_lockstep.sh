#!/usr/bin/env bash
# Cycle-by-cycle pin comparison of the Verilog TT top against the Chisel-emitted
# TT tops (run `sbt "runMain viterbi.EmitTT"` in chisel/ first).
#   bash equiv/run_lockstep.sh [cycles] [seed] [current|legacy|all]
#
#  current: default-architecture tops (GEN_DIR/*.sv) against the small-core
#           RTL in REF_SRC (default: src/ of commit REF_COMMIT=d646fd9 on
#           asic-gf180-k7-opt, which includes the Mode 1 read_en fix; read
#           with git show). If an older project.v still drives uio in Mode 1
#           regardless of ui_in[5], it is patched with the read_en fix
#           (uio_oe = (mode && ui_in[5]) ? 8'hFF : 8'h00) first.
#  legacy:  legacy-architecture tops (GEN_DIR/legacy/*_noren.sv) against src/
#           of this checkout (asic-gf180-k7-3x4 RTL).
# GEN_DIR / LOCKSTEP_BUILD override the input and scratch directories.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GEN="${GEN_DIR:-$HERE/../generated/tt}"
CYCLES=${1:-300000}
SEED=${2:-1}
WHICH=${3:-all}
BUILD="${LOCKSTEP_BUILD:-$HERE/../build/lockstep}"
mkdir -p "$BUILD"

LEGACY_SRCS="project.v viterbi_core.v branch_metric.v expected_bits.v ham2.v ham3.v acs_core.v pm_bank.v
      survivor_mem.v traceback_v2.v sym_unpacker_4x.v sym_unpacker_2x3.v bit_packer_8x.v"
CURRENT_SRCS="project.v viterbi_core.v branch_metric.v expected_bits.v acs_core.v pm_shift.v
      survivor_latch.v traceback_v2.v sym_unpacker_4x.v sym_unpacker_2x3.v bit_packer_8x.v"

ref_current() {
  local dir="$BUILD/ref_current"
  if [ -n "$REF_SRC" ]; then
    rm -rf "$dir"; mkdir -p "$dir"; cp "$REF_SRC"/*.v "$dir/"
  else
    rm -rf "$dir"; mkdir -p "$dir"
    for f in $CURRENT_SRCS; do git -C "$ROOT" show "${REF_COMMIT:-d646fd9}:src/$f" > "$dir/$f"; done
  fi
  if grep -q "assign uio_oe  = mode ? 8'hFF       : 8'h00;" "$dir/project.v"; then
    sed -i "s/assign uio_oe  = mode ? 8'hFF       : 8'h00;/assign uio_oe  = (mode \&\& ui_in[5]) ? 8'hFF : 8'h00;/" "$dir/project.v"
    echo "patched $dir/project.v with the Mode 1 read_en fix"
  fi
  echo "$dir"
}

status=0
run() {  # label refdir "srcs" dutfile module K D G0 G1
  local label=$1 ref=$2 srcs=$3 dut=$4 mod=$5 k=$6 d=$7 g0=$8 g1=$9
  local out="$BUILD/$mod.vvp"
  iverilog -g2012 -o "$out" -DCHISEL_TOP="$mod" -DK=$k -DD=$d -DG0=$g0 -DG1=$g1 \
    -DCYCLES=$CYCLES -DSEED=$SEED -I "$ref" \
    $(for f in $srcs; do echo "$ref/$f"; done) "$dut" "$HERE/tb_lockstep.v"
  local log; log=$(vvp -n "$out")
  echo "[$label] $(echo "$log" | grep -E "LOCKSTEP|MISMATCH" | head -5)"
  echo "$log" | grep -q "mismatches=0 PASS" || status=1
}

# name K D G0 G1 (generators in decimal, as test/Makefile passes them)
VARIANTS="K7_D32_G171_133 7 32 121 91
K5_D24_G23_35 5 24 19 29
K7_D42_G171_133 7 42 121 91
K3_D12_G7_5 3 12 7 5"

if [ "$WHICH" = current ] || [ "$WHICH" = all ]; then
  REF=$(ref_current | tail -1)
  while read -r name k d g0 g1; do
    f=$(ls "$GEN"/tt_um_ashvin_viterbi_${name}_W*_mod_srpm_latch.sv)
    run current "$REF" "$CURRENT_SRCS" "$f" "$(basename "$f" .sv)" $k $d $g0 $g1
  done <<< "$VARIANTS"
fi
if [ "$WHICH" = legacy ] || [ "$WHICH" = all ]; then
  while read -r name k d g0 g1; do
    f="$GEN/legacy/tt_um_ashvin_viterbi_${name}_W8_noren.sv"
    run legacy "$ROOT/src" "$LEGACY_SRCS" "$f" "$(basename "$f" .sv)" $k $d $g0 $g1
  done <<< "$VARIANTS"
fi
exit $status
