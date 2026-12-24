#!/bin/bash
# first-bit BER against the start value C of the states other than 0 (magnitudes 0..3, step 0.41)
# usage: start.sh <threads>
O=/mnt/d/viterbi-ci/v2/surv/ber/start.txt; : > $O
for e in 2 3 4; do
  n=3000000; [ $e = 4 ] && n=12000000
  nice -n 5 /root/v2surv/vitsim start -e $e -n $n -t $1 -s 77 -q 0.41 -C 0,3,6,9,12,15,16,18,22,-1 >> $O 2>&1
done
echo done >> $O
