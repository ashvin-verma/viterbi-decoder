# =============================================================================
# ooc.tcl -- out-of-context synthesis + implementation of one module on the
# PYNQ-Z2 part, with post-route timing and utilisation.
#
#   vivado -mode batch -source ooc.tcl -tclargs <outdir> <top> <period_ns> <file> [<file> ...]
#   env OOC_GENERICS = "NAME=value NAME=value" (not an argument: vivado.bat
#   splits arguments at '=')
#
# The top must have a clock port "clk" (a BUFG inside the top is what makes
# clock skew and the buffer's own limit real; see ooc_wrap.v). Other clocks:
# env OOC_XDC = extra constraint file. All files are read as SystemVerilog.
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

foreach f $files { read_verilog -sv $f }
set gargs {}
foreach g $gens { lappend gargs -generic $g }
eval synth_design -top $top -part xc7z020clg400-1 -mode out_of_context {*}$gargs {*}$synth_xtra
create_clock -period $period -name clk [get_ports clk]
if {[info exists ::env(OOC_XDC)]} { read_xdc $::env(OOC_XDC) }
report_utilization -file synth_util.rpt

opt_design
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
report_pulse_width -file pulse_width.rpt
report_design_analysis -logic_level_distribution -file logic_levels.rpt

set p   [lindex [get_timing_paths -max_paths 1 -setup] 0]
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
close $fh
if {[envd OOC_DCP 0]} { write_checkpoint -force post_route.dcp }
puts "OOC_DONE [format {WNS %.3f Fmax %.1f} $wns $fmax]"
