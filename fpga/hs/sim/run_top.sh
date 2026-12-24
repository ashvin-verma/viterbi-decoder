#!/bin/bash
# usage (WSL): [NLANE=n] [TOPDIR=name] run_top.sh [test function name pattern]
# (TOPDIR: build directory under ~/hsv, default top; another one lets two runs go side by side)
# The full build behind its AXI port, driven by host/hs_board.py (cocotb, Icarus Verilog).
set -e
cd "$(dirname "$0")"
VENV=/mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv
[ -f $VENV/bin/activate ] && source $VENV/bin/activate
B=$HOME/hsv; T=$B/${TOPDIR:-top}; mkdir -p $T
[ -x $B/hsv_model ] || g++ -O3 -march=native -std=c++17 -pthread -o $B/hsv_model ../model/hsv_model.cpp
HS=$(cd .. && pwd)
SRC=""
for f in hsv_prim hsv_acs hsv_tb hsv_core hsv_gauss hsv_ber_lane hsv_ber hsv_sync ccsds_frame rs_dec ccsds_rx \
         hsv_awgn hsv_dma hsv_rx_unit hsv_axil hsv_sys hsv_clkgen top_hs; do SRC="$SRC $HS/rtl/$f.v"; done
cp ../rtl/*.mem $T/
cat > $T/Makefile <<MK
SIM = icarus
TOPLEVEL_LANG = verilog
VERILOG_SOURCES = $SRC $HS/sim/tb_hs_top.v
COMPILE_ARGS = -g2012 -DSIM -Ptb_hs_top.NLANE=${NLANE:-1}
COCOTB_TOPLEVEL = tb_hs_top
COCOTB_TEST_MODULES = test_hs_top
include \$(shell cocotb-config --makefiles)/Makefile.sim
MK
cd $T
rm -rf "$T/sim_build"          # NLANE is not a dependency make knows of
export PYTHONPATH=$HS/sim HSV_MODEL=$B/hsv_model COCOTB_TEST_FILTER="$1"
make 2>&1 | tee $T/run.log | grep -v "sorry\|Unable to get\|screen size" | grep -E "INFO.*(test_hs_top|hs_top|cocotb.regression)|rror|FAIL|PASS|assert|frames sent" | cut -c1-600
