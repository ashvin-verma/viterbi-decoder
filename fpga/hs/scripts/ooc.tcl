# =============================================================================
# ooc.tcl -- out-of-context synthesis + implementation of one module on the
# PYNQ-Z2 part, with post-route timing and utilisation.
#
#   vivado -mode batch -source ooc.tcl -tclargs <outdir> <top> <period_ns> <file> [<file> ...]
#   env OOC_GENERICS = "NAME=value NAME=value" (not an argument: vivado.bat
#   splits arguments at '=')
#
# The top must have a clock port "clk" (a BUFG inside the top is what makes
# clock skew and the buffer's own limit real; see ooc_wrap.v). A second,
# unrelated clock: env OOC_CLK2 = "<port> <period_ns>". env OOC_XDC = extra
# constraint file. Files are read as SystemVerilog; a .mem file is copied to
# the run directory.
# Results: <outdir>/summary.txt and report files. Nothing is written outside
# <outdir>.
# =============================================================================
set outdir  [lindex $argv 0]
set top     [lindex $argv 1]
set period  [lindex $argv 2]
set files   [lrange $argv 3 end]
file mkdir $outdir
cd $outdir
set_param general.maxThreads 4

proc envd {name def} { if {[info exists ::env($name)]} { return $::env($name) } else { return $def } }
set place_dir [envd OOC_PLACE Default]
set route_dir [envd OOC_ROUTE Explore]
set physopt   [envd OOC_PHYSOPT AggressiveExplore]
set synth_xtra [envd OOC_SYNTH ""]
set gens [envd OOC_GENERICS ""]

foreach f $files {
    if {[file extension $f] eq ".mem"} { file copy -force $f . } else { read_verilog -sv $f }
}
set gargs {}
foreach g $gens { lappend gargs -generic $g }
# one thread: every further one is a helper process of more than 1 GB
set_param general.maxThreads 1
eval synth_design -top $top -part xc7z020clg400-1 -mode out_of_context {*}$gargs {*}$synth_xtra
set_param general.maxThreads 4
create_clock -period $period -name clk [get_ports clk]
# a second, unrelated clock: OOC_CLK2 = "<port> <period_ns>"
set clk2 [envd OOC_CLK2 ""]
if {$clk2 ne ""} {
    create_clock -period [lindex $clk2 1] -name [lindex $clk2 0] [get_ports [lindex $clk2 0]]
    set_clock_groups -asynchronous -group clk -group [lindex $clk2 0]
}
if {[info exists ::env(OOC_XDC)]} { read_xdc -unmanaged $::env(OOC_XDC) }   ;# unmanaged: loops allowed
report_utilization -file synth_util.rpt

opt_design -directive NoBramPowerOpt      ;# its enables end up in the critical paths
place_design -directive $place_dir
if {$physopt ne "none"} { phys_opt_design -directive $physopt }
route_design -directive $route_dir
if {[get_property SLACK [get_timing_paths -max_paths 1 -setup]] < 0 && $physopt ne "none"} {
    phys_opt_design -directive AggressiveExplore
    route_design -directive $route_dir
}

report_timing_summary -file timing_summary.rpt
report_utilization -file util.rpt
report_utilization -hierarchical -file util_hier.rpt
report_timing -max_paths 10 -nworst 1 -file timing_paths.rpt
# worst endpoint per register name (bus bits and array elements folded): where else it is tight
set seen [dict create]
set fh [open timing_spots.txt w]
foreach tp [get_timing_paths -max_paths 2000 -nworst 1 -setup -slack_lesser_than 0.3] {
    set e [regsub -all {\[[0-9]+\]} [get_property ENDPOINT_PIN $tp] {[*]}]
    if {![dict exists $seen $e]} {
        dict set seen $e 1
        puts $fh [format "%7.3f  lv %2d  %s -> %s" [get_property SLACK $tp] [get_property LOGIC_LEVELS $tp] \
            [regsub -all {\[[0-9]+\]} [get_property STARTPOINT_PIN $tp] {[*]}] $e]
    }
}
close $fh
report_pulse_width -file pulse_width.rpt
report_design_analysis -logic_level_distribution -file logic_levels.rpt

if {$clk2 ne ""} {
    set c2 [lindex $clk2 0]
    set p2 [lindex [get_timing_paths -max_paths 1 -setup -group $c2] 0]
    report_timing -max_paths 5 -nworst 1 -group $c2 -file timing_paths_$c2.rpt
}
set p   [lindex [get_timing_paths -max_paths 1 -setup -group clk] 0]
set wns [get_property SLACK $p]
set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
set fmax [expr {1000.0 / ($period - $wns)}]
proc ucount {pat} { return [llength [get_cells -hier -filter "IS_PRIMITIVE && $pat"]] }
set lut  [ucount {REF_NAME =~ LUT*}]
set lram [ucount {REF_NAME =~ RAM* && REF_NAME !~ RAMB*}]
set srl  [ucount {REF_NAME =~ SRL*}]
set ff   [ucount {REF_NAME =~ FD*}]
set b36  [ucount {REF_NAME =~ RAMB36*}]
set b18  [ucount {REF_NAME =~ RAMB18*}]
set dsp  [ucount {REF_NAME =~ DSP48*}]
set cy   [ucount {REF_NAME == CARRY4}]
set fh [open summary.txt w]
puts $fh "top $top generics {$gens} period $period place $place_dir route $route_dir physopt $physopt"
puts $fh [format "WNS %.3f ns  WHS %.3f ns  Fmax %.1f MHz" $wns $whs $fmax]
puts $fh "cells: LUT $lut  LUTRAM $lram  SRL $srl  FF $ff  CARRY4 $cy  RAMB36 $b36  RAMB18 $b18  DSP $dsp"
puts $fh "critical path: [get_property STARTPOINT_PIN $p] -> [get_property ENDPOINT_PIN $p]  levels [get_property LOGIC_LEVELS $p]  datapath [get_property DATAPATH_DELAY $p] ns"
if {$clk2 ne ""} {
    set w2 [get_property SLACK $p2]
    puts $fh [format "%s: period %s  WNS %.3f ns  Fmax %.1f MHz  critical path: %s -> %s  levels %s" $c2 [lindex $clk2 1] $w2 \
        [expr {1000.0 / ([lindex $clk2 1] - $w2)}] [get_property STARTPOINT_PIN $p2] [get_property ENDPOINT_PIN $p2] [get_property LOGIC_LEVELS $p2]]
}
close $fh
if {[envd OOC_DCP 0]} { write_checkpoint -force post_route.dcp }
puts "OOC_DONE [format {WNS %.3f Fmax %.1f} $wns $fmax]"
