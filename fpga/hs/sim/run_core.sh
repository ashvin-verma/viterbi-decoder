#!/bin/bash
# usage (WSL): run_core.sh [steps] ; runs the decoder core testbench for ARCH 0,1,2 and several gap modes
set -e
cd "$(dirname "$0")"
N=${1:-20000}
B=$HOME/hsv; mkdir -p $B
g++ -O3 -march=native -std=c++17 -pthread -o $B/hsv_model ../model/hsv_model.cpp
RTL="../rtl/hsv_prim.v ../rtl/hsv_acs.v ../rtl/hsv_tb.v ../rtl/hsv_core.v"
run() { # arch gap rate qmode ebn0 seed
  $B/hsv_model gen $B/vec 2 $N $3 $4 3.5 124 $5 $6 > $B/gen.log
  iverilog -g2012 -o $B/tb_core.vvp -P tb_hsv_core.ARCH=$1 -P tb_hsv_core.GAP=$2 -P tb_hsv_core.NSTEP=$N -P tb_hsv_core.SEED=$6 tb_hsv_core.v $RTL
  echo "rate $3 qmode $4 ebn0 $5: $(grep -c . $B/gen.log) lanes, $(awk '{s+=$(NF-4)} END{print s}' $B/gen.log) model bit errors vs source; $(vvp -n $B/tb_core.vvp +pre=$B/vec | grep -E 'RESULT|MISMATCH|unexpected' | tail -3)"
}
run 2 0 0 4 2.0 11
run 2 1 0 4 1.0 12
run 2 2 4 3 4.0 13
run 0 0 0 4 2.0 14
run 0 1 2 4 3.0 15
run 1 1 0 3 2.0 16
run 1 2 3 1 5.0 17
