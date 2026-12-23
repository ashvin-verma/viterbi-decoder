# The decoder core in one clock region: a path between two regions sees about
# 0.2 ns of clock skew (the regions are fed by different horizontal clock
# rows), one inside a region much less.
create_pblock pb_core
add_cells_to_pblock pb_core [get_cells u]
resize_pblock pb_core -add {CLOCKREGION_X1Y1:CLOCKREGION_X1Y1}
