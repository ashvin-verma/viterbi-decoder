# Floorplan of the full build. The device has six clock regions; a lane has
# its small skew and its block RAMs and DSPs at hand if it lies in one of them.
#
#   X0Y2 (half: processor)   X1Y2  3 lanes
#   X0Y1 (half: processor)   X1Y1  3 lanes
#   X0Y0  3 lanes            X1Y0  3 lanes, 4 with 13 lanes (it is the largest)
#
# The fast part of the receive chain goes next to the processor: decoder and
# node sync in X0Y1, signal source in X0Y2. Everything on the bus clock
# (Reed-Solomon decoders, interleavers, registers) is free, and so are the radius
# tables, each of which serves two lanes.
set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5} X1Y1 {6 7 8} X1Y2 {9 10 11}]
if {$nlane == 13} { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5 12} X1Y1 {6 7 8} X1Y2 {9 10 11}] }
if {$nlane == 14} { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5 12} X1Y1 {6 7 8 13} X1Y2 {9 10 11}] }
if {$nlane == 8}  { set plan [list X0Y0 {0 1} X1Y0 {2 3} X1Y1 {4 5} X1Y2 {6 7}] }
if {$nlane == 10} { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5} X1Y1 {6 7} X1Y2 {8 9}] }
foreach {region lanes} $plan {
    create_pblock pb_$region
    set cells {}
    foreach l $lanes { lappend cells "u_ber/g_lane[$l].u_lane" }
    add_cells_to_pblock pb_$region [get_cells $cells]
    resize_pblock pb_$region -add "CLOCKREGION_$region:CLOCKREGION_$region"
}
create_pblock pb_rxcore
add_cells_to_pblock pb_rxcore [get_cells {u_rxu/u_rx/u_core u_rxu/u_rx/u_nsync u_rxu/u_rx/u_depunc
    u_rxu/u_rx/g_str[0].g_on.u_fsync u_rxu/u_rx/g_str[1].g_on.u_fsync
    u_rxu/u_rx/g_str[0].g_on.u_derand u_rxu/u_rx/g_str[1].g_on.u_derand}]
resize_pblock pb_rxcore -add {CLOCKREGION_X0Y1:CLOCKREGION_X0Y1}
create_pblock pb_rxsrc
add_cells_to_pblock pb_rxsrc [get_cells {u_rxu/u_chan u_rxu/u_loop}]
resize_pblock pb_rxsrc -add {CLOCKREGION_X0Y2:CLOCKREGION_X0Y2}
