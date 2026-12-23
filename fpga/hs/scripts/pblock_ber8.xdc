# BER tester with 8 lanes: each pair of lanes (they share a radius table) in a
# clock region of its own. Inside a region the clock skew is small, and a lane
# finds its block RAMs and DSPs close by.
foreach {i reg} {0 CLOCKREGION_X0Y0 1 CLOCKREGION_X1Y0 2 CLOCKREGION_X1Y1 3 CLOCKREGION_X1Y2} {
    create_pblock pb_pair$i
    add_cells_to_pblock pb_pair$i [get_cells [list "u/g_lane[[expr {2*$i}]].u_lane" "u/g_lane[[expr {2*$i+1}]].u_lane" "u/g_tab[$i].u_ftab"]]
    resize_pblock pb_pair$i -add "$reg:$reg"
}
