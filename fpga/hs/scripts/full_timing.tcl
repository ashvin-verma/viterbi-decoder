# Clocks and crossings of the full build. The bus clock comes from the
# processing system's own constraints (clk_fpga_0, 50 MHz), the fast clocks are
# derived from it by the MMCM.
set ca [get_clocks clk_fpga_0]
set cb [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT1]]
set cr [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT0]]
# Everything that crosses goes through toggles, levels or Gray pointers behind
# two synchroniser flops, or is data that has been standing still for at
# least one bus cycle (20 ns) when it is looked at. 15 ns at the most keeps
# the bits of a pointer and the data behind a toggle in order.
foreach cf [list $cb $cr] {
    set_max_delay -datapath_only 15.0 -from $ca -to $cf
    set_max_delay -datapath_only 15.0 -from $cf -to $ca
}
# the two fast clocks have nothing to do with each other
set_clock_groups -asynchronous -group $cb -group $cr
