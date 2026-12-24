#!/bin/bash
# usage: run_cells.sh   (in WSL)   the builds that instantiate library cells, against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=${WORK:-/tmp/ip_tb_cells_pmw}; mkdir -p $W; S=../../src
F="tb_ip.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
TOP=r33                         # the rows and packing project_v2.v builds by default (33 rows, PACK = 2)
fail=0; cnt=0
one() { # define[+define] models K Q|rROWS kind mode N gaps [PACK]
  local dw=2; [ $5 = hard ] && dw=0
  local rows=$(($4*($3-1))) pk=${9:-0} tie= defs=; case $4 in r*) rows=${4#r};; esac; [ $pk = 2 ] && tie=tie0
  for x in ${1//+/ }; do defs="$defs -D$x"; done
  local tag=$1_k$3q$4$5_$6$tie
  python model.py $W/$tag $3 $4 $5 $7 11 $6 $tie > $W/$tag.txt || { fail=1; return; }
  iverilog -g2012 $defs -s tb_ip -Ptb_ip.K=$3 -Ptb_ip.ROWS=$rows -Ptb_ip.PACK=$pk -Ptb_ip.DOUBTW=$dw -Ptb_ip.N=$7 -Ptb_ip.GAPS=$8 -o $W/$tag.vvp $F $2 || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL")
  cnt=$((cnt+1)); echo "$1 pack=$pk gaps=$8 | $(cut -d, -f1-2 $W/$tag.txt | cut -c1-48) | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
GF="../gf180_gate_model.v ../gf180_icg_model.v"; SK="sky130_cell_model.v"
one VITERBI_GF180  "$GF" 7 4 soft 2 2000 1
one VITERBI_LATCH  "" 7 4 hard random 2000 0
one VITERBI_GF180  "$GF" 7 5 soft random 2000 0
one VITERBI_SKY130 "$SK" 7 4 soft 2 2000 1
one VITERBI_SKY130 "$SK" 7 4 hard random 2000 0
for d in VITERBI_GF180 VITERBI_SKY130 VITERBI_SKY130+VITERBI_SKY130_MUXLATCH; do
  m="$SK"; [ $d = VITERBI_GF180 ] && m="$GF"
  one $d "$m" 7 $TOP soft 2 2000 1 2; one $d "$m" 7 $TOP hard random 2000 0 2
done
echo "$cnt runs"; [ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
