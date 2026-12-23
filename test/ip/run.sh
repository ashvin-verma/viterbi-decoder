#!/bin/bash
# usage: run.sh  (in WSL)   every build style x code x noise point against the model
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate
W=/tmp/ip_tb; mkdir -p $W; S=../../src
F="tb_ip.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_mem.v $S/viterbi_core_ip.v"
one() { # K Q kind mode N gaps define
  local dw=2; [ $3 = hard ] && dw=0
  local tag=k$1q$2$3_$4
  [ -f $W/$tag.exp ] || python model.py $W/$tag $1 $2 $3 $5 7 $4 || return 1
  iverilog -g2012 ${7:+-D$7} -s tb_ip -Ptb_ip.K=$1 -Ptb_ip.Q=$2 -Ptb_ip.DOUBTW=$dw -Ptb_ip.N=$5 -Ptb_ip.GAPS=$6 -o $W/$tag.vvp $F || return 1
  echo "  ${7:-flops} gaps=$6: $(vvp -n $W/$tag.vvp +pre=$W/$tag)"
}
rm -f /tmp/ip_tb/*.exp
for d in "" VITERBI_LATCH; do
  for m in clean 4 1 random; do for k in hard soft; do one 7 4 $k $m 6000 0 $d; done; done
  one 7 5 soft 2 6000 1 $d; one 7 3 hard 3 4000 0 $d
  one 5 2 soft 2 4000 0 $d; one 9 4 soft 2 4000 0 $d; one 9 5 hard random 3000 1 $d
done
