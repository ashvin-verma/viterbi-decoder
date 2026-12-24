#!/bin/bash
cd /mnt/d/viterbi-ci/wt-v2-surv/model/surv
for r in "$@"; do python3 ber_report.py /mnt/d/viterbi-ci/v2/surv/ber $r > /mnt/d/viterbi-ci/v2/surv/ber/report_$r.txt 2>&1; done
