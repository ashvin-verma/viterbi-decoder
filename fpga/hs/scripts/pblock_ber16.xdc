# BER tester with 16 lanes: two pairs of lanes (a pair shares a radius table)
# per clock region, in the four regions that have no processor in them.
foreach {i reg} {0 CLOCKREGION_X0Y0 1 CLOCKREGION_X1Y0 2 CLOCKREGION_X1Y1 3 CLOCKREGION_X1Y2} {
    create_pblock pb_quad$i
    set cells {}
    foreach l [list [expr {4*$i}] [expr {4*$i+1}] [expr {4*$i+2}] [expr {4*$i+3}]] { lappend cells "u/g_lane[$l].u_lane" }
    foreach t [list [expr {2*$i}] [expr {2*$i+1}]] { lappend cells "u/g_tab[$t].u_ftab" }
    add_cells_to_pblock pb_quad$i [get_cells $cells]
    resize_pblock pb_quad$i -add "$reg:$reg"
}
