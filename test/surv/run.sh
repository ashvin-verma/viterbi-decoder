#!/bin/bash
# usage: run.sh [quick|smoke|cells]   (in WSL)   viterbi_core_ip with surv_unit against model_surv.py:
# build styles x rows x bits per traceback x packed or not x noise points
cd "$(dirname "$0")" || exit 1
source /mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/activate 2>/dev/null
W=/tmp/surv_tb; mkdir -p $W; S=../../src
F="tb_surv.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
fail=0; cnt=0
one() { # K ROWS NDEC PACK kind mode N gaps define
  local dw=2; [ $5 = hard ] && dw=0
  local tie=; [ $4 = 2 ] && tie=tie0        # PACK = 2 builds the other tie rule
  local tag=k$1r$2n$3$5_$6_$7$tie
  [ -f $W/$tag.n ] || python3 model_surv.py $W/$tag $1 $2 $3 $5 $7 7 $6 same $tie > $W/$tag.txt || { echo "model failed: $tag"; fail=1; return; }
  local defs= mods=              # $9: defines joined by '+'; library cell builds need their models
  for x in ${9//+/ }; do defs="$defs -D$x"; done
  case "$9" in *GF180*) mods="../gf180_gate_model.v";; *SKY130*) mods="../ip/sky130_cell_model.v";; esac
  iverilog -g2012 $defs -s tb_surv -Ptb_surv.K=$1 -Ptb_surv.ROWS=$2 -Ptb_surv.NDEC=$3 -Ptb_surv.PACK=$4 -Ptb_surv.DOUBTW=$dw \
     -Ptb_surv.N=$7 -Ptb_surv.NE=$(cat $W/$tag.n) -Ptb_surv.GAPS=$8 -o $W/$tag.vvp $F $mods || { fail=1; return; }
  local r; r=$(vvp -n $W/$tag.vvp +pre=$W/$tag | grep -E "PASS|FAIL|bit ")
  echo "${9:-flops} pack=$4 gaps=$8 | $(cut -d, -f1-2 $W/$tag.txt | cut -c1-52) | ${r:-NO RESULT}"
  cnt=$((cnt+1))
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
if [ "$1" = cells ]; then   # the builds that instantiate library cells (models: test/gf180_gate_model.v, test/ip/sky130_cell_model.v)
  for d in VITERBI_GF180 VITERBI_SKY130 VITERBI_SKY130+VITERBI_SKY130_MUXLATCH; do
    one 7 26 1 2 soft 2 2000 1 $d; one 7 24 1 0 soft random 2000 0 $d; one 7 44 2 1 soft 3 2000 0 $d
  done
  echo "$cnt runs"; [ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"; exit $fail
fi
if [ "$1" = smoke ]; then   # one of each kind, a few minutes
  one 7 24 1 1 soft 4 3000 0 ""; one 7 26 1 1 soft 2 3000 1 VITERBI_LATCH; one 7 44 2 1 soft 2 3000 0 VITERBI_LATCH
  one 7 68 2 0 soft 3 3000 0 ""; one 7 9 3 0 soft 3 2000 1 VITERBI_LATCH; one 6 15 1 1 soft random 2000 0 ""
  one 7 31 1 1 hard random 3000 1 VITERBI_LATCH; one 7 90 3 1 soft random 3000 0 ""
  one 7 26 1 2 soft 2 3000 1 VITERBI_LATCH; one 7 24 1 2 hard random 3000 0 ""; one 7 44 2 2 soft random 3000 0 ""
  one 7 26 1 2 soft clean 3000 0 ""; one 6 15 1 2 soft 3 2000 0 VITERBI_LATCH
  echo "$cnt runs"; [ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"; exit $fail
fi
for d in "" VITERBI_LATCH; do
  for pk in 0 1 2; do
    one 7 24 1 $pk soft clean 3000 0 $d; one 7 24 1 $pk hard 4 3000 0 $d; one 7 24 1 $pk soft 1 3000 0 $d
    one 7 24 1 $pk soft random 3000 0 $d; one 7 24 1 $pk hard random 3000 0 $d
    one 7 26 1 $pk soft 2 3000 1 $d          # rows not a multiple of K-1
    one 7 33 1 $pk soft 3 3000 0 $d          # the most one symbol period allows
    one 7 31 1 $pk hard random 3000 1 $d
    one 7 44 2 $pk soft 2 3000 0 $d          # two bits per traceback
    one 7 68 2 $pk soft 3 3000 0 $d          # the most two periods allow
    one 7 59 2 $pk hard random 3000 1 $d
    one 7 90 3 $pk soft random 3000 0 $d
    one 7 9 3 $pk soft 3 2000 1 $d           # NDEC > rows left over, first burst before the wrap
    one 7 7 1 $pk soft 2 2000 0 $d
    one 7 30 1 $pk soft 2 3000 0 $d; one 7 12 2 $pk soft 3 2000 1 $d   # multiples of K-1: rows numbered {q, p}
    [ "$1" = quick ] && continue
    one 5 8 1 $pk soft 2 3000 0 $d; one 5 17 2 $pk soft random 3000 1 $d   # K = 5, one bit a traceback: at most 9 rows (10 clocks a symbol)
    one 9 24 1 $pk soft 2 1500 0 $d; one 9 100 1 $pk hard random 1500 1 $d; one 9 200 2 $pk soft 2 1500 0 $d
    one 6 15 1 $pk soft random 2000 0 $d     # K-1 butterflies mod 3 = 1
  done
done
echo "$cnt runs"
[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
