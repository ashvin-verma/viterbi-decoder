cd /mnt/d/viterbi-ci/wt-v2-surv/model/surv; g++ -O3 -march=native -pthread -o /root/v2surv/vitsim_tie vitsim.cpp || exit 1
O=/mnt/d/viterbi-ci/v2/surv/ber2/tie.txt; : > $O
for x in 0 1 3 2; do echo "tie option $x" >> $O
 /root/v2surv/vitsim_tie ber -r 12 -e 3.75 -n 40000000 -t 1 -s 5 -c q3:0.4101,h -d 30,39,128 -x $x | grep BER >> $O
 /root/v2surv/vitsim_tie ber -r 78 -e 6.75 -n 40000000 -t 1 -s 5 -c q3:0.2298 -d 30,39,128 -x $x | grep BER >> $O
done; echo end >> $O
