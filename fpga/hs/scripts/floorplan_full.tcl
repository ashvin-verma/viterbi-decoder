# Floorplan of the full build. The device has six clock regions; a lane has
# its small skew and its block RAMs and DSPs at hand if it lies in one of them.
#
#   X0Y2 (half: processor)  the 14th lane   X1Y2  3 lanes
#   X0Y1 (half: processor)                  X1Y1  3 lanes
#   X0Y0  3 lanes                           X1Y0  3 lanes, 4 from 13 lanes on (the largest)
#
# The decoder of the receive chain and what is around it on its clock go to
# X0Y1. Everything on the bus clock (Reed-Solomon decoder, interleavers,
# registers), from 13 lanes on the signal source of the receive chain, and the
# radius tables are free. Lanes 2k and 2k+1 share a radius table, so they are in the same or in
# neighbouring regions.
switch $nlane {
    8  { set plan [list X0Y0 {0 1} X1Y0 {2 3} X1Y1 {4 5} X1Y2 {6 7}] }
    10 { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5} X1Y1 {6 7} X1Y2 {8 9}] }
    12 { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5} X1Y1 {6 7 8} X1Y2 {9 10 11}] }
    13 { set plan [list X0Y0 {0 1 2} X1Y0 {3 4 5 6} X1Y1 {7 8 9} X1Y2 {10 11 12}] }
    14 { set plan [list X0Y0 {0 1 2} X0Y2 {3} X1Y0 {4 5 6 7} X1Y1 {8 9 10} X1Y2 {11 12 13}] }
    default { error "no floorplan for $nlane lanes" }
}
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
if {$nlane <= 12} {
    create_pblock pb_rxsrc
    add_cells_to_pblock pb_rxsrc [get_cells {u_rxu/u_chan u_rxu/u_loop}]
    resize_pblock pb_rxsrc -add {CLOCKREGION_X0Y2:CLOCKREGION_X0Y2}
}
