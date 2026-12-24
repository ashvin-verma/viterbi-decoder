#!/bin/bash
# usage: run.sh [quick]   (in WSL)   every build style x code x noise point against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=${WORK:-/tmp/ip_tb_pmw}; mkdir -p $W; S=../../src       # not ip_tb: the .exp files there have other reset values
F="tb_ip.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
TOP=r33                         # the rows and packing project_v2.v builds by default (33 rows, PACK = 2)
fail=0; cnt=0
one() { # K Q|rROWS kind mode N gaps define PACK [PMW] [sat: the model saturates too]
  local dw=2; [ $3 = hard ] && dw=0
  local rows=$(($2*($1-1))) pk=${8:-0} tie=; case $2 in r*) rows=${2#r};; esac; [ $pk = 2 ] && tie=tie0
  export PMW=${9:-0}; export SAT=0; [ "${10}" = sat ] && SAT=1
  local tag=k$1q$2$3_$4_$5$tie\_w$PMW${10}
  [ -f $W/$tag.exp ] || python model.py $W/$tag $1 $2 $3 $5 7 $4 $tie > $W/$tag.txt || { echo "model failed: $tag"; fail=1; return; }
  iverilog -g2012 ${7:+-D$7} -s tb_ip -Ptb_ip.K=$1 -Ptb_ip.ROWS=$rows -Ptb_ip.PACK=$pk -Ptb_ip.DOUBTW=$dw -Ptb_ip.N=$5 -Ptb_ip.GAPS=$6 -Ptb_ip.PMW=$PMW -o $W/$tag.vvp $F || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL")
  cnt=$((cnt+1)); echo "${7:-flops} pack=$pk gaps=$6 PMW=$PMW ${10:+model saturates }| $(cut -d, -f1-2 $W/$tag.txt | cut -c1-48) | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
for d in "" VITERBI_LATCH; do
  for m in clean 4 1 random; do for k in hard soft; do one 7 4 $k $m 3000 0 "$d" 0; done; done
  one 7 5 soft 2 3000 1 "$d" 0; one 7 3 hard 3 2000 0 "$d" 0
  one 7 $TOP hard 4 3000 0 "$d" 2; one 7 $TOP soft random 3000 0 "$d" 2; one 7 $TOP soft 2 3000 1 "$d" 2
  one 7 4 soft 3 2000 0 "$d" 1
  # saturating metrics, plain rows and the chip's packed ones.
  for c in "4 0" "$TOP 2"; do set -- "$1" $c
    # Hard, 3 bits, against the unbounded model: no bit may differ, whatever the input.
    for m in clean 4 1 random burst; do one 7 $2 hard $m 3000 0 "$d" $3 3; done
    # Soft, 4 bits, against the unbounded model on a noise channel, and against a saturating model on any input.
    for m in clean 4 1; do one 7 $2 soft $m 3000 0 "$d" $3 4; done
    for m in 1 random burst; do one 7 $2 soft $m 3000 0 "$d" $3 4 sat; done
    # Soft, 4 bits, magnitudes of at most 2: exact again, unbounded model, adversarial input.
    one 7 $2 soft burst2 3000 0 "$d" $3 4
  done
  one 7 5 hard burst 3000 1 "$d" 0 3
  [ "$1" = quick ] && continue
  one 5 2 soft 2 3000 0 "$d" 0; one 9 4 soft 2 1500 0 "$d" 0; one 9 5 hard random 1500 1 "$d" 0
done
echo "$cnt runs"; [ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
