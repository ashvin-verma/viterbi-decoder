# Power of a full build with the activity of its running lanes instead of
# Vivado's default guess (12.5 toggles per 100 clocks): in RTL simulation the
# registers of a BER lane at 4 dB toggle 37.6 times per 100 clocks (ACS 38,
# traceback 44, noise generator 47).
#   vivado -mode batch -source full_power.tcl -tclargs <run dir>
cd [lindex $argv 0]
open_checkpoint post_route.dcp
set_operating_conditions -ambient_temp 25
report_power -file power_default.rpt
foreach c {u_ber u_rxu} {
    set_switching_activity -toggle_rate 37.6 -static_probability 0.5 -type {register dsp bram} -hier [get_cells $c]
}
report_power -file power_active.rpt
