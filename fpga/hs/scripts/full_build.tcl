# =============================================================================
# full_build.tcl -- synthesis, implementation and bitstream of rtl/top_hs.v
# (non-project flow; run_full.ps1 calls it).
#
#   vivado -mode batch -source full_build.tcl -tclargs <outdir> <bd project dir> <hs dir>
# env (all optional):
#   FULL_NLANE FULL_COPY           lanes, hsv_acs COPY
#   FULL_MULT FULL_DIVB FULL_DIVR  MMCM (hsv_clkgen): f = 50 MHz * MULT / DIV
#   FULL_FLOORPLAN                 Tcl file with the floorplan, or "none"
#   FULL_PLACE FULL_ROUTE FULL_PHYSOPT  directives
#   FULL_BUILD                     32-bit build id, hex (git commit)
#   FULL_SYNTH_DCP                 start from this synthesised checkpoint
#   FULL_BIT                       1: write the bitstream even if timing fails
# A bitstream is written only if every clock closes setup and hold.
# =============================================================================
lassign $argv outdir bddir hs
file mkdir $outdir
cd $outdir
set_param general.maxThreads 4
proc envd {name def} { if {[info exists ::env($name)] && $::env($name) ne ""} { return $::env($name) } else { return $def } }
set nlane [envd FULL_NLANE 12]
set copy  [envd FULL_COPY 0]
set mult  [envd FULL_MULT 21.0]
set divb  [envd FULL_DIVB 3]
set divr  [envd FULL_DIVR 3.0]
set build [envd FULL_BUILD 00000000]
set khzb  [expr {round(50000.0 * $mult / $divb)}]
set khzr  [expr {round(50000.0 * $mult / $divr)}]
set physopt [envd FULL_PHYSOPT AggressiveExplore]
puts "FULL lanes $nlane copy $copy clk_b $khzb kHz clk_r $khzr kHz"

set dcp [envd FULL_SYNTH_DCP ""]
if {$dcp eq ""} {
    create_project -in_memory -part xc7z020clg400-1
    set_property board_part tul.com.tw:pynq-z2:part0:1.0 [current_project]
    set_property target_language Verilog [current_project]
    read_bd $bddir/hs_bd.srcs/sources_1/bd/system/system.bd
    read_verilog $bddir/hs_bd.gen/sources_1/bd/system/hdl/system_wrapper.v
    foreach f {hsv_prim hsv_acs hsv_tb hsv_core hsv_gauss hsv_ber_lane hsv_ber hsv_sync ccsds_frame rs_dec ccsds_rx
               hsv_awgn hsv_dma hsv_rx_unit hsv_axil hsv_sys hsv_clkgen top_hs} { read_verilog -sv $hs/rtl/$f.v }
    foreach f {hsv_ftab hsv_trig} { file copy -force $hs/rtl/$f.mem . }
    read_xdc $hs/../zynq_zc7020/constraints/ps7_pins.xdc
    # one thread: every further one is a helper process of more than 1 GB
    set_param general.maxThreads 1
    synth_design -top top_hs -part xc7z020clg400-1 -generic NLANE=$nlane -generic COPY=$copy \
        -generic MULT=$mult -generic DIV_B=$divb -generic DIV_R=$divr \
        -generic KHZ_B=$khzb -generic KHZ_R=$khzr -generic BUILD=32'h$build
    set_param general.maxThreads 4
    report_utilization -file synth_util.rpt
    write_checkpoint -force synth.dcp
} else {
    open_checkpoint $dcp
}
source $hs/scripts/full_timing.tcl
set fp [envd FULL_FLOORPLAN "none"]
if {$fp ne "none"} { source $hs/scripts/$fp }

opt_design -directive NoBramPowerOpt      ;# its enables end up in the critical paths
place_design -directive [envd FULL_PLACE Default]
if {$physopt ne "none"} { phys_opt_design -directive $physopt }
route_design -directive [envd FULL_ROUTE Explore]
if {[get_property SLACK [get_timing_paths -max_paths 1 -setup]] < 0 && $physopt ne "none"} {
    phys_opt_design -directive AggressiveExplore
    route_design -directive [envd FULL_ROUTE Explore]
}
write_checkpoint -force post_route.dcp

report_timing_summary -max_paths 5 -file timing_summary.rpt
report_utilization -file util.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file util_hier.rpt
report_clock_utilization -file clock_util.rpt
report_pulse_width -file pulse_width.rpt
report_power -file power.rpt
report_cdc -details -file cdc.rpt
report_methodology -file methodology.rpt
report_drc -file drc.rpt
report_route_status -file route_status.rpt

# ---- summary
set cks [list aclk $ca clk_b $cb clk_r $cr]
set fh [open summary.txt w]
puts $fh "top top_hs lanes $nlane copy $copy build $build place [envd FULL_PLACE Default] route [envd FULL_ROUTE Explore] physopt $physopt floorplan $fp"
set ok 1
foreach {name ck} $cks {
    set per [get_property PERIOD $ck]
    set ps [lindex [get_timing_paths -max_paths 1 -setup -group $ck] 0]
    set ph [lindex [get_timing_paths -max_paths 1 -hold -group $ck] 0]
    set ws [get_property SLACK $ps]; set wh [get_property SLACK $ph]
    if {$ws < 0 || $wh < 0} { set ok 0 }
    puts $fh [format "%-5s period %.3f  WNS %.3f  WHS %.3f  Fmax %.1f MHz  critical: %s -> %s  levels %s" $name $per $ws $wh \
        [expr {1000.0 / ($per - $ws)}] [get_property STARTPOINT_PIN $ps] [get_property ENDPOINT_PIN $ps] [get_property LOGIC_LEVELS $ps]]
}
# crossings between the clocks and pulse widths
set pa [lindex [get_timing_paths -max_paths 1 -setup] 0]
set wa [get_property SLACK $pa]
set wh [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
if {$wa < 0 || $wh < 0} { set ok 0 }
set wpws [get_property STATS.WPWS [current_design]]
puts $fh [format "all   WNS %.3f  WHS %.3f  timing %s" $wa $wh [expr {$ok ? "MET" : "NOT MET"}]]
close $fh
# worst endpoint per register name, fast clocks
set fh [open timing_spots.txt w]
foreach {name ck} [list clk_b $cb clk_r $cr] {
    set seen [dict create]
    foreach tp [get_timing_paths -max_paths 3000 -nworst 1 -setup -group $ck -slack_lesser_than 0.15] {
        set e [regsub -all {\[[0-9]+\]} [get_property ENDPOINT_PIN $tp] {[*]}]
        if {![dict exists $seen $e]} {
            dict set seen $e 1
            puts $fh [format "%s %7.3f  lv %2d  %s -> %s" $name [get_property SLACK $tp] [get_property LOGIC_LEVELS $tp] \
                [regsub -all {\[[0-9]+\]} [get_property STARTPOINT_PIN $tp] {[*]}] $e]
        }
    }
}
close $fh
if {$ok || [envd FULL_BIT 0]} { write_bitstream -force top_hs.bit }
puts "FULL_DONE timing [expr {$ok ? "met" : "not met"}]"
