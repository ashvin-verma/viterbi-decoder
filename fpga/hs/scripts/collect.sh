#!/bin/bash
# usage (Git Bash or WSL): collect.sh <runs dir> [tag ...]
# One line per out-of-context run: post-route timing and utilisation, taken
# from summary.txt and util.rpt (physical LUTs, not LUT primitives).
R=${1:?runs dir}; shift
printf "%-14s %-14s %-18s %6s %7s %7s %6s %6s %5s %5s %5s %4s\n" tag top generics period WNS Fmax LUT FF BR36 BR18 LUTRAM DSP
for d in ${@:-$(ls $R)}; do
  s=$R/$d/summary.txt; u=$R/$d/util.rpt
  [ -f $s ] || continue
  top=$(sed -n '1s/^top \([^ ]*\).*/\1/p' $s); gen=$(sed -n '1s/.*generics {\([^}]*\)}.*/\1/p' $s | tr ' ' ',')
  per=$(sed -n '1s/.*period \([0-9.]*\).*/\1/p' $s)
  wns=$(sed -n '2s/WNS \([-0-9.]*\).*/\1/p' $s); fmax=$(sed -n '2s/.*Fmax \([0-9.]*\).*/\1/p' $s)
  lut=$(awk -F'|' '/\| Slice LUTs /{gsub(/ /,"",$3); print $3; exit}' $u)
  ff=$(awk -F'|' '/\| Slice Registers /{gsub(/ /,"",$3); print $3; exit}' $u)
  lr=$(awk -F'|' '/LUT as Memory /{gsub(/ /,"",$3); print $3; exit}' $u)
  b36=$(awk -F'|' '/\|   RAMB36\/FIFO/{gsub(/ /,"",$3); print $3; exit}' $u)
  b18=$(awk -F'|' '/\|   RAMB18 /{gsub(/ /,"",$3); print $3; exit}' $u)
  dsp=$(awk -F'|' '/\| DSPs /{gsub(/ /,"",$3); print $3; exit}' $u)
  printf "%-14s %-14s %-18s %6s %7s %7s %6s %6s %5s %5s %5s %4s\n" $d $top "${gen:--}" $per $wns $fmax $lut $ff $b36 $b18 $lr $dsp
  sed -n '5p' $s | sed 's/^/    /'
done
