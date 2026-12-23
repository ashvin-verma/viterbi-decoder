# Clocks and crossings of the full build. The bus clock comes from the
# processing system's own constraints (clk_fpga_0, 50 MHz), the fast clocks are
# derived from it by the MMCM.
set ca [get_clocks clk_fpga_0]
set cb [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT1]]
set cr [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT0]]
set cbn [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT1B]]
set crn [get_clocks -of_objects [get_pins u_clk/u_mmcm/CLKOUT0B]]
# Everything that crosses goes through toggles, levels or Gray pointers behind
# two synchroniser flops, or is data that has been standing still for at
# least one bus cycle (20 ns) when it is looked at. 15 ns at the most keeps
# the bits of a pointer and the data behind a toggle in order.
foreach cf [list $cb $cr $cbn $crn] {
    set_max_delay -datapath_only 15.0 -from $ca -to $cf
    set_max_delay -datapath_only 15.0 -from $cf -to $ca
}
# the two fast clocks have nothing to do with each other
set_clock_groups -asynchronous -group [list $cb $cbn] -group [list $cr $crn]
# clock enables: from the inverted clock to the buffer at the clock's root,
# taken one and a half periods later (hsv_clkgen.v)
foreach {cn c} [list $cbn $cb $crn $cr] {
    set_multicycle_path 2 -setup -from $cn -to $c
    set_multicycle_path 1 -hold  -from $cn -to $c
}
# gain, noise scale and quantiser mode only change while a block is stopped.
# (Lanes share these registers: the wires are long.)
set_false_path -from [get_cells -hierarchical -filter {IS_SEQUENTIAL && (NAME =~ */c_pos_reg* || NAME =~ */c_neg_reg* || NAME =~ */qm_reg* || NAME =~ */sc_reg*)}]
