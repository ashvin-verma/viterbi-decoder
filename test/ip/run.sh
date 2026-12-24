#!/bin/bash
# usage: run.sh [quick]   (in WSL)   every build style x code x noise point against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=${WORK:-/tmp/ip_tb_pmw}; mkdir -p $W; S=../../src       # not ip_tb: the .exp files there have other reset values
F="tb_ip.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_mem.v $S/viterbi_core_ip.v"
fail=0
one() { # K Q kind mode N gaps define [PMW] [sat: the model saturates too]
  local dw=2; [ $3 = hard ] && dw=0
  export PMW=${8:-0}; export SAT=0; [ "$9" = sat ] && SAT=1
  local tag=k$1q$2$3_$4_$5_w$PMW$9
  [ -f $W/$tag.exp ] || python model.py $W/$tag $1 $2 $3 $5 7 $4 > $W/$tag.txt || { echo "model failed: $tag"; fail=1; return; }
  iverilog -g2012 ${7:+-D$7} -s tb_ip -Ptb_ip.K=$1 -Ptb_ip.Q=$2 -Ptb_ip.DOUBTW=$dw -Ptb_ip.N=$5 -Ptb_ip.GAPS=$6 -Ptb_ip.PMW=$PMW -o $W/$tag.vvp $F || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL")
  echo "${7:-flops} gaps=$6 PMW=$PMW ${9:+model saturates }| $(cut -d, -f1-2 $W/$tag.txt | cut -c1-48) | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
for d in "" VITERBI_LATCH; do
  for m in clean 4 1 random; do for k in hard soft; do one 7 4 $k $m 3000 0 $d; done; done
  one 7 5 soft 2 3000 1 $d; one 7 3 hard 3 2000 0 $d
  # saturating metrics. Hard, 3 bits, against the unbounded model: no bit may differ, whatever the input.
  for m in clean 4 1 random burst; do one 7 4 hard $m 3000 0 "$d" 3; done
  one 7 5 hard burst 3000 1 "$d" 3
  # Soft, 4 bits, against the unbounded model on a noise channel, and against a saturating model on any input.
  for m in clean 4 1; do one 7 4 soft $m 3000 0 "$d" 4; done
  for m in 1 random burst; do one 7 4 soft $m 3000 0 "$d" 4 sat; done
  # Soft, 4 bits, magnitudes of at most 2: exact again, unbounded model, adversarial input.
  one 7 4 soft burst2 3000 0 "$d" 4
  [ "$1" = quick ] && continue
  one 5 2 soft 2 3000 0 $d; one 9 4 soft 2 1500 0 $d; one 9 5 hard random 1500 1 $d
done
[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
