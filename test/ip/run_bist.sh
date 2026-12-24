#!/bin/bash
# usage: run_bist.sh   (in WSL)   self-test mode of project_v2
cd "$(dirname "$0")" || exit 1
W=${WORK:-/tmp/ip_tb_bist_pmw}; mkdir -p $W; S=../../src
F="tb_bist.v $S/project_v2.v $S/vit_bist.v $S/vit_depunc.v $S/sym_unpacker_4x.v $S/bit_packer_8x.v $S/ccsds_tx.v $S/rs_par_mem.v $S/vit_tech.v $S/pm_mem.v $S/acs_bfly.v $S/surv_array.v $S/surv_unit.v $S/viterbi_core_ip.v"
fail=0
for c in 0 1 2; do
  iverilog -g2012 -s tb_bist -Ptb_bist.CASE=$c -o $W/t.vvp $F || { fail=1; continue; }
  r=$(vvp -n $W/t.vvp | grep -E "PASS|FAIL"); echo "${r:-NO RESULT}"
  case "$r" in PASS*) ;; *) fail=1 ;; esac
done
[ $fail = 0 ] && echo "ALL PASS" || echo "SOME FAILED"
exit $fail
