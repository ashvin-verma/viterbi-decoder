#!/bin/bash
# usage (WSL): run_prim.sh ; the parts of the RTL that instantiate Xilinx
# primitives (hsv_less8 in hsv_acs.v), with the vendor's simulation models:
# the comparator for all operands, then the whole core against the model.
set -e
cd "$(dirname "$0")"
B=$HOME/hsv; mkdir -p $B
U=/mnt/d/Xilinx/Vivado/2024.2/data/verilog/src/unisims
D="-DSYNTHESIS -DXIL_XECLIB"
iverilog -g2012 $D -s tb_less8 -o $B/tb_less8.vvp tb_less8.v ../rtl/hsv_acs.v $U/LUT6_2.v $U/CARRY4.v
vvp -n $B/tb_less8.vvp | grep RESULT
[ -x $B/hsv_model ] || g++ -O3 -march=native -std=c++17 -pthread -o $B/hsv_model ../model/hsv_model.cpp
$B/hsv_model gen $B/vp 2 5000 0 4 3.0 124 1.5 77 > $B/gen.log 2>&1
iverilog -g2012 $D -s tb_hsv_core -o $B/tb_core_prim.vvp -P tb_hsv_core.ARCH=2 -P tb_hsv_core.L=124 -P tb_hsv_core.NSTEP=5000 -P tb_hsv_core.GAP=1 \
  tb_hsv_core.v ../rtl/hsv_prim.v ../rtl/hsv_acs.v ../rtl/hsv_tb.v ../rtl/hsv_core.v $U/LUT6_2.v $U/CARRY4.v
vvp -n $B/tb_core_prim.vvp +pre=$B/vp | grep RESULT
