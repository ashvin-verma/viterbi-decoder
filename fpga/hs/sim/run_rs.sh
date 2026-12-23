#!/bin/bash
# usage (WSL): run_rs.sh [codewords per run]
# Reed-Solomon decoder: reference self-test, then rs_dec.v against the
# reference in both bases: no gaps, random gaps, cut-off codewords.
set -e
cd "$(dirname "$0")"
N=${1:-420}
B=$HOME/hsv; mkdir -p $B
PY=/mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/python
[ -x $PY ] || PY=python3
$PY ../model/rs_ref.py selftest 200
seed=100
for dual in 1 0; do
  iverilog -g2012 -o $B/tb_rs_$dual.vvp -P tb_rs_dec.DUAL=$dual tb_rs_dec.v ../rtl/rs_dec.v ../rtl/hsv_prim.v
  for mode in b2b gaps trunc; do
    seed=$((seed + 1))
    out=$($PY ../model/rs_ref.py gen $B/rs $dual $mode $N $seed)
    echo "$out"
    nclk=$(echo "$out" | sed 's/.*, \([0-9]*\) clocks/\1/')
    vvp -n $B/tb_rs_$dual.vvp +pre=$B/rs +nclk=$nclk +ncw=$N | grep -E "RESULT|BYTE|FLAG|burst|latency" | tail -6
  done
done
