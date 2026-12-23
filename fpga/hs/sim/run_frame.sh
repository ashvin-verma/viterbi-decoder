#!/bin/bash
# usage (WSL): run_frame.sh ; frame sync / derandomiser / FIFO and interleaver testbenches
set -e
cd "$(dirname "$0")"
B=$HOME/hsv; mkdir -p $B
PY=/mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/python
for seed in 1 2; do
  $PY ../model/chain_ref.py fsync $B/fs $seed
  for gap in 0 1; do
    iverilog -g2012 -o $B/tb_frame.vvp -P tb_ccsds_frame.GAP=$gap tb_ccsds_frame.v ../rtl/ccsds_frame.v
    vvp -n $B/tb_frame.vvp +pre=$B/fs | grep -E "RESULT|byte "
  done
done
iverilog -g2012 -o $B/tb_afifo.vvp tb_hsv_afifo.v ../rtl/ccsds_frame.v && vvp -n $B/tb_afifo.vvp | grep -E "RESULT|word "
for depth in 1 2 5 8; do
  $PY ../model/chain_ref.py ilv $B/ilv 7 $depth 3
  iverilog -g2012 -o $B/tb_ilv.vvp -P tb_ccsds_ilv.DEPTH=$depth tb_ccsds_ilv.v ../rtl/ccsds_frame.v
  vvp -n $B/tb_ilv.vvp +pre=$B/ilv +gap=7 | grep -E "RESULT|int "
done
