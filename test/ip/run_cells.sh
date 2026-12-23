#!/bin/bash
# usage: run_cells.sh   (in WSL)   the builds that instantiate library cells, against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=/tmp/ip_tb_cells; mkdir -p $W; S=../../src
F="tb_ip.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
fail=0
one() { # define models K Q kind mode N gaps
  local dw=2; [ $5 = hard ] && dw=0
  local tag=$1_k$3q$4$5_$6
  python model.py $W/$tag $3 $4 $5 $7 11 $6 > $W/$tag.txt || { fail=1; return; }
  iverilog -g2012 -D$1 -s tb_ip -Ptb_ip.K=$3 -Ptb_ip.Q=$4 -Ptb_ip.DOUBTW=$dw -Ptb_ip.N=$7 -Ptb_ip.GAPS=$8 -o $W/$tag.vvp $F $2 || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL")
  echo "$1 gaps=$8 | $(cut -d, -f1-2 $W/$tag.txt | cut -c1-48) | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
GF="../gf180_gate_model.v ../gf180_icg_model.v"; SK="sky130_cell_model.v"
one VITERBI_GF180  "$GF" 7 4 soft 2 2000 1
one VITERBI_LATCH  "" 7 4 hard random 2000 0
one VITERBI_GF180  "$GF" 7 5 soft random 2000 0
one VITERBI_SKY130 "$SK" 7 4 soft 2 2000 1
one VITERBI_SKY130 "$SK" 7 4 hard random 2000 0
[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
