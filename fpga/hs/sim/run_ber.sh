#!/bin/bash
# usage (WSL): run_ber.sh <arch> <rate> <qmode> <gain> <scale> <seed> <cycles> [ncore]
# RTL test channel + decoder (hsv_ber) against the bit-exact model: the error
# counters must be equal.
set -e
cd "$(dirname "$0")"
ARCH=$1; RATE=$2; QM=$3; GAIN=$4; SCALE=$5; SEED=$6; CYC=$7; NC=${8:-2}
C=1; [ "$ARCH" = 2 ] && C=2
B=$HOME/hsv; mkdir -p $B
g++ -O3 -march=native -std=c++17 -pthread -o $B/hsv_model ../model/hsv_model.cpp
RTL="hsv_prim.v hsv_acs.v hsv_tb.v hsv_core.v hsv_gauss.v hsv_ber_lane.v hsv_ber.v"
cd ../rtl
iverilog -g2012 -o $B/tb_ber_$ARCH.vvp -P tb_hsv_ber.NCORE=$NC -P tb_hsv_ber.ARCH=$ARCH ../sim/tb_hsv_ber.v $RTL
vvp -n $B/tb_ber_$ARCH.vvp +rate=$RATE +qmode=$QM +gain=$GAIN +scale=$SCALE +seed=$SEED +cycles=$CYC | grep "RTL core" > $B/ber_rtl.txt
cat $B/ber_rtl.txt
BITS=$(awk 'NR==1{print $7}' $B/ber_rtl.txt); CY=$(awk 'NR==1{print $5}' $B/ber_rtl.txt)
$B/hsv_model hw . $NC $C 124 $RATE $QM $GAIN $SCALE $SEED $CY 22 $BITS -$((CY-6)) > $B/ber_model.txt
cat $B/ber_model.txt
python3 - $B/ber_rtl.txt $B/ber_model.txt <<'PY'
import re, sys
rtl = [list(map(int, re.findall(r'\d+', l))) for l in open(sys.argv[1])]
mod = open(sys.argv[2]).read().splitlines()
ok = True
for r, m in zip(rtl, mod):
    core, cyc, bits, errs, raw = r
    mm = re.search(r'raw\((\d+) sym\) (\d+); bits (\d+) errs (\d+) raw', m)
    good = mm and int(mm.group(3)) == bits and int(mm.group(4)) == errs and int(mm.group(2)) == raw
    ok &= bool(good)
    print(f"core {core}: bits {bits} errs rtl {errs} model {mm.group(4) if mm else '?'}; raw rtl {raw} model {mm.group(2) if mm else '?'} -> {'MATCH' if good else 'DIFFER'}")
print("RESULT", "PASS" if ok and rtl else "FAIL")
PY
