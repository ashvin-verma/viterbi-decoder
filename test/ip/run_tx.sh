#!/bin/bash
# usage: run_tx.sh [define]   (in WSL)   transmitter with its parity in the metric memory, against ccsds_tx
cd "$(dirname "$0")" || exit 1
W=${WORK:-/tmp/ip_tb_tx_pmw}; mkdir -p $W; S=../../src
F="tb_tx.v $S/project_v2.v $S/vit_bist.v $S/vit_depunc.v $S/sym_unpacker_4x.v $S/bit_packer_8x.v $S/ccsds_tx.v $S/rs_par_mem.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
[ "$1" = VITERBI_GF180 ] && F="$F ../gf180_gate_model.v ../gf180_icg_model.v"
fail=0
one() { # rs rand rate stall
  iverilog -g2012 ${D:+-D$D} -s tb_tx -Ptb_tx.RS=$1 -Ptb_tx.RAND=$2 -Ptb_tx.RATE=$3 -Ptb_tx.STALL=$4 -o $W/t.vvp $F || { fail=1; return; }
  local r; r=$(vvp -n $W/t.vvp | grep -E "PASS|FAIL"); echo "${D:-flops} | ${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
}
D=$1
one 1 1 0 0; one 1 0 2 1; one 1 1 4 1; one 0 1 0 0
[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
