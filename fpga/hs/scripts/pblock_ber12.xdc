# BER tester with 12 lanes: three lanes in each of the four clock regions that
# have no processor in them. The radius tables (one for two lanes) are left to
# the placer.
foreach {i reg} {0 CLOCKREGION_X0Y0 1 CLOCKREGION_X1Y0 2 CLOCKREGION_X1Y1 3 CLOCKREGION_X1Y2} {
    create_pblock pb_tri$i
    set cells {}
    foreach l [list [expr {3*$i}] [expr {3*$i+1}] [expr {3*$i+2}]] { lappend cells "u/g_lane[$l].u_lane" }
    add_cells_to_pblock pb_tri$i [get_cells $cells]
    resize_pblock pb_tri$i -add "$reg:$reg"
}
