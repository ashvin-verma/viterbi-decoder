#!/bin/bash
# usage (WSL): run_rs.sh [codewords per run] [iverilog|verilator]
# Reed-Solomon decoder: reference self-test, then rs_dec.v against the
# reference in both bases: no gaps, random gaps, cut-off codewords, resets.
# Build products and vectors go to $HOME/hsv, nothing into the repository.
set -e
cd "$(dirname "$0")"
N=${1:-420}
SIM=${2:-iverilog}
B=$HOME/hsv; mkdir -p $B
PY=/mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/python
[ -x $PY ] || PY=python3
SRC="tb_rs_dec.v ../rtl/rs_dec.v ../rtl/hsv_prim.v"
$PY ../model/rs_ref.py selftest 200
seed=100
for dual in 1 0; do
  if [ "$SIM" = verilator ]; then
    rm -rf $B/vl_rs_$dual
    verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH --top-module tb_rs_dec -GDUAL=$dual \
        -Mdir $B/vl_rs_$dual -o tb_rs $SRC > $B/vl_rs_$dual.log 2>&1 || { tail -20 $B/vl_rs_$dual.log; exit 1; }
    RUN="$B/vl_rs_$dual/tb_rs"
  else
    iverilog -g2012 -o $B/tb_rs_$dual.vvp -P tb_rs_dec.DUAL=$dual $SRC
    RUN="vvp -n $B/tb_rs_$dual.vvp"
  fi
  for mode in b2b gaps trunc rst; do
    seed=$((seed + 1))
    out=$($PY ../model/rs_ref.py gen $B/rs $dual $mode $N $seed)
    echo "$out"
    nclk=$(echo "$out" | sed 's/.*, \([0-9]*\) clocks/\1/')
    nout=$(echo "$out" | sed 's/.*expect \([0-9]*\) out.*/\1/')
    $RUN +pre=$B/rs +nclk=$nclk +ncw=$nout | grep -E "RESULT|BYTE|FLAG|burst|latency" | tail -6
  done
done
