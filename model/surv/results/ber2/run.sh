#!/bin/bash
# supplementary BER run: the depths of the row counts under discussion, 3-bit input, all rates. usage: run.sh <threads> [rate ...]
T=$1; shift
cd /mnt/d/viterbi-ci/wt-v2-surv/model/surv
export BER_NMAX_SCALE=0.3 BER_DEPTHS=30,32,34,36,38,39,40,44,56,128 BER_FORMATS=q3 BER_GROUPS=soft
nice -n 2 python3 ber_campaign.py /root/v2surv/vitsim /mnt/d/viterbi-ci/v2/surv/ber2 $T "$@" >> /mnt/d/viterbi-ci/v2/surv/ber2/campaign.log 2>&1
echo "exit $?" >> /mnt/d/viterbi-ci/v2/surv/ber2/campaign.log
