#!/bin/bash
# usage: run_top.sh   (in WSL)   project_v2, Mode 0, all receive rates, against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=${WORK:-/tmp/ip_tb_top_pmw}; mkdir -p $W; S=../../src
export PMW=4                              # the top's default: 4-bit metrics saturating at 15
F="tb_top.v $S/project_v2.v $S/vit_bist.v $S/rs_par_mem.v $S/vit_depunc.v $S/sym_unpacker_4x.v $S/bit_packer_8x.v $S/ccsds_tx.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
TOP=r33; TIE=tie0               # must describe project_v2.v's defaults: 33 rows, PACK = 2
fail=0; cnt=0
one() { # rate mode N gaps [sat: the model saturates too; otherwise it is unbounded]
  export SAT=0; [ "$5" = sat ] && SAT=1
  local tag=r$1_$2
  python model.py $W/$tag 7 $TOP soft $3 5 $2 $1 $TIE > $W/$tag.txt || { fail=1; return; }
  iverilog -g2012 -s tb_top -Ptb_top.N=$3 -Ptb_top.GAPS=$4 -Ptb_top.RATE=$1 -o $W/$tag.vvp $F || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL")
  cnt=$((cnt+1)); echo "rate code $1 gaps=$4 | $(cut -d: -f2 $W/$tag.txt | cut -c1-70) | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
one 0 3 1500 0; one 0 random 1500 1 sat; one 0 burst2 1500 0
one 1 4 1500 0; one 2 5 1500 1; one 3 6 1500 0; one 4 7 1500 0; one 4 random 1500 1
one 1 random 1500 0; one 2 random 1500 0; one 3 random 1500 0     # punctured: 4 bits are the full range
echo "$cnt runs"; [ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
