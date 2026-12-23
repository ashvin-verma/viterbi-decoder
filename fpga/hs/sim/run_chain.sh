#!/bin/bash
# usage (WSL): run_chain.sh [quick]
# Depuncturer / node sync tests (tb_hsv_sync) and the whole receive chain
# (tb_ccsds_rx) against model/chain_ref.py. Build products go to $HOME/hsv.
# SHARE=1: chain tests with one Reed-Solomon decoder for both streams.
SHARE=${SHARE:-0}
set -e
cd "$(dirname "$0")"
B=$HOME/hsv; mkdir -p $B
PY=/mnt/c/Users/ashvi/Documents/viterbi-decoder/.venv/bin/python
[ -x $PY ] || PY=python3
CORE="../rtl/hsv_prim.v ../rtl/hsv_acs.v ../rtl/hsv_tb.v ../rtl/hsv_core.v ../rtl/hsv_sync.v"
CHAIN="$CORE ../rtl/ccsds_frame.v ../rtl/rs_dec.v ../rtl/ccsds_rx.v"
# node sync threshold per rate: between the counts measured in and out of
# sync (table in rtl/hsv_sync.v)
TH=(450 235 160 100 70)

sync() { # arch rate ebn0 bits junk0 junk1 gap
  $PY ../model/chain_ref.py sync $B/sy $((RANDOM % 1000)) $2 $3 $4 $5 $6 0
  iverilog -g2012 -o $B/tb_sync$1.vvp -P tb_hsv_sync.ARCH=$1 tb_hsv_sync.v $CORE
  vvp -n $B/tb_sync$1.vvp +pre=$B/sy +rate=$2 +auto=1 +gap=$7 +thresh=${TH[$2]} +tail=$(($4 - 6000)) | grep -E "RESULT|stream"
}
chain() { # arch rate ebn0 depth frames junk0 junk1 gap [rs flen]
  local rs=${9:-1} flen=${10:-0}
  local dlen=$((rs ? 223 * $4 : flen))
  $PY ../model/chain_ref.py chain $B/ch 7 $2 $3 $4 $5 $6 $7 $rs $flen
  iverilog -g2012 -o $B/tb_chain$1.vvp -P tb_ccsds_rx.ARCH=$1 -P tb_ccsds_rx.SHARE=$SHARE -P tb_ccsds_rx.FLEN=$dlen tb_ccsds_rx.v $CHAIN
  vvp -n $B/tb_chain$1.vvp +pre=$B/ch +rate=$2 +depth=$4 +gap=$8 +thresh=${TH[$2]} +rs=$rs | grep -E "RESULT|stream"
}

if [ "$1" != quick ] && [ $SHARE = 0 ]; then
  # scripted slips: depuncturer bit-exact against the model, all rates
  iverilog -g2012 -o $B/tb_sync2.vvp -P tb_hsv_sync.ARCH=2 tb_hsv_sync.v $CORE
  for rate in 0 1 2 3 4; do
    $PY ../model/chain_ref.py sync $B/sy 3 $rate 4.0 12000 0 1 3
    vvp -n $B/tb_sync2.vvp +pre=$B/sy +rate=$rate +auto=0 +gap=3 | grep -E "RESULT"
  done
  # automatic node sync from the worst alignments
  sync 2 0 2.5 30000 1 0 0
  sync 2 2 3.5 60000 3 2 1
  sync 2 4 4.5 90000 7 4 0
  sync 0 3 4.0 60000 5 0 1
fi
# whole chain
chain 2 0 2.6 1 12 1 0 0
if [ "$1" != quick ]; then
  chain 2 0 2.6 4 6 0 1 1
  chain 2 2 3.6 2 12 2 3 0
  chain 0 4 4.6 1 30 5 0 0
  chain 2 0 5.0 1 16 1 0 3 0 100
fi
