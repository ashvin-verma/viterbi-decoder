# Timing constraints of tt_um_ashvin_viterbi2.
#
# The first part is LibreLane's own base.sdc (what the flow uses when a design
# gives no file), unchanged. The second part describes the latch words of
# vit_tech.v, which a timer cannot work out by itself.

# ---------------------------------------------------------------- base.sdc
set clock_port __VIRTUAL_CLK__
if { [info exists ::env(CLOCK_PORT)] } {
    set port_count [llength $::env(CLOCK_PORT)]
    if { $port_count > "0" } {
        set ::clock_port [lindex $::env(CLOCK_PORT) 0]
    }
}
set port_args [get_ports $clock_port]
create_clock {*}$port_args -name $clock_port -period $::env(CLOCK_PERIOD)

set input_delay_value [expr $::env(CLOCK_PERIOD) * $::env(IO_DELAY_CONSTRAINT) / 100]
set output_delay_value [expr $::env(CLOCK_PERIOD) * $::env(IO_DELAY_CONSTRAINT) / 100]

set_max_fanout $::env(MAX_FANOUT_CONSTRAINT) [current_design]
if { [info exists ::env(MAX_TRANSITION_CONSTRAINT)] } {
    set_max_transition $::env(MAX_TRANSITION_CONSTRAINT) [current_design]
}
if { [info exists ::env(MAX_CAPACITANCE_CONSTRAINT)] } {
    set_max_capacitance $::env(MAX_CAPACITANCE_CONSTRAINT) [current_design]
}

set clk_input [get_port $clock_port]
set clk_indx [lsearch [all_inputs] $clk_input]
set all_inputs_wo_clk [lreplace [all_inputs] $clk_indx $clk_indx ""]
set all_inputs_wo_clk_rst $all_inputs_wo_clk
set clocks [get_clocks $clock_port]

set_input_delay $input_delay_value -clock $clocks $all_inputs_wo_clk_rst
set_output_delay $output_delay_value -clock $clocks [all_outputs]

if { ![info exists ::env(SYNTH_CLK_DRIVING_CELL)] } {
    set ::env(SYNTH_CLK_DRIVING_CELL) $::env(SYNTH_DRIVING_CELL)
}
set_driving_cell \
    -lib_cell [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 1] \
    $all_inputs_wo_clk_rst
set_driving_cell \
    -lib_cell [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 0] \
    -pin [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 1] \
    $clk_input

set cap_load [expr $::env(OUTPUT_CAP_LOAD) / 1000.0]
set_load $cap_load [all_outputs]
set_clock_uncertainty $::env(CLOCK_UNCERTAINTY_CONSTRAINT) $clocks
set_clock_transition $::env(CLOCK_TRANSITION_CONSTRAINT) $clocks
set_timing_derate -early [expr 1-[expr $::env(TIME_DERATING_CONSTRAINT) / 100]]
set_timing_derate -late [expr 1+[expr $::env(TIME_DERATING_CONSTRAINT) / 100]]

if { [info exists ::env(OPENLANE_SDC_IDEAL_CLOCKS)] && $::env(OPENLANE_SDC_IDEAL_CLOCKS) } {
    unset_propagated_clock [all_clocks]
} else {
    set_propagated_clock [all_clocks]
}

# ------------------------------------------------------------ latch words
# Every storage bit of the path-metric and survivor memories is the cell u_l
# of a vit_word, written while (pulse & sel), the output of the word's gate
# u_en, is high. See vit_tech.v for the rule its users keep:
#   pulse  high for the first half of the write cycle
#   sel    from flops that change a full cycle before the pulse and not again
#          until half a cycle after it
#   d      from flops that change on the edge the pulse starts at
# and nothing reads a word in the cycle it is written.
#
# So no path goes on through a latch from its enable or data pin, and the
# timer must not count one: on the GF180 mux latch it would see
# flop -> enable -> latch -> read mux -> adder -> flop as one cycle, fail it,
# and the flow would spend its buffers there. What has to hold instead is
# that data and pulse arrive within the half cycle the pulse lasts, and sel
# within the cycle it is given. set_max_delay to a pin inside the design ends
# the paths there and checks exactly that. (OpenSTA notes for each pin that it
# "is not a valid endpoint" and then does it.)
set vit_T    $::env(CLOCK_PERIOD)
set vit_half [expr {$vit_T / 2.0}]
# (A1: the data pin when the Sky130 latch is a mux2_1, VITERBI_SKY130_MUXLATCH;
#  its enable pin is S, as on GF180)
set vit_d    [get_pins -quiet {*.u_l/I1 *.u_l/D *.u_l/A1}]
set vit_g    [get_pins -quiet {*.u_l/S *.u_l/GATE}]
set vit_pul  [get_pins -quiet {*.u_w.u_en/A1 *.u_w.u_en/A}]
set vit_sel  [get_pins -quiet {*.u_w.u_en/A2 *.u_w.u_en/B}]
if { [llength $vit_d] > 0 } {
    set_max_delay $vit_half -to $vit_d
    set_max_delay $vit_half -through $vit_pul -to $vit_g
    set_max_delay $vit_T    -through $vit_sel -to $vit_g
}
