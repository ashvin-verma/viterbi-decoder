#!/bin/bash
# Gate-level run of a synthesis probe's netlist (from D:/viterbi-ci/v2/synth.sh) with the
# PDK's cell models, against model_surv.py. The testbench parameters must be the probe's.
# usage (in WSL): gl.sh <probe tag> <gf180|sky130> <ROWS> <NDEC> <PACK> <hard|soft> <mode> <N> <gaps>
cd "$(dirname "$0")" || exit 1
TAG=$1; P=$2; ROWS=$3; NDEC=$4; PACK=$5; KIND=$6; MODE=$7; N=$8; GAPS=$9
[[ "$TAG" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "bad tag"; exit 1; }
NL=/root/v2synth/$TAG/netlist.v; [ -f $NL ] || { echo "no netlist for $TAG"; exit 1; }
W=/tmp/surv_gl; mkdir -p $W
if [ $P = gf180 ]; then
  V=$(ls -d /root/pdk/ciel/gf180mcu/versions/*/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog | head -1)
  LIB="$V/primitives.v $V/gf180mcu_fd_sc_mcu7t5v0.v"
else
  V=/root/pdk_sky130/sky130A/libs.ref/sky130_fd_sc_hd/verilog
  LIB="$V/primitives.v $V/sky130_fd_sc_hd.v"
fi
dw=2; [ $KIND = hard ] && dw=0
tie=; [ $PACK = 2 ] && tie=tie0
t=gl_${TAG}_${KIND}_${MODE}_$N
python3 model_surv.py $W/$t 7 $ROWS $NDEC $KIND $N 7 $MODE same $tie > $W/$t.txt || { echo "model failed"; exit 1; }
iverilog -g2012 -DGL -DFUNCTIONAL -DUNIT_DELAY=#1 -s tb_surv -Ptb_surv.DOUBTW=$dw -Ptb_surv.N=$N -Ptb_surv.NE=$(cat $W/$t.n) -Ptb_surv.GAPS=$GAPS \
  -o $W/$t.vvp tb_surv.v $NL $LIB 2> $W/$t.cmp || { head -5 $W/$t.cmp; echo "compile failed"; exit 1; }
echo "$TAG gaps=$GAPS | $(cut -d, -f1-2 $W/$t.txt | cut -c1-52) | $(vvp -n $W/$t.vvp +pre=$W/$t | grep -E 'PASS|FAIL|bit ' | head -3)"
