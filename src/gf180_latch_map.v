// Yosys techmap for GF180 latches. LibreLane's gf180mcu config has no latch
// map, which left survivor_latch's $_DLATCH_P_ cells unmapped. Referenced from
// config.json (SYNTH_LATCH_MAP); not a design source.
module \$_DLATCH_P_ (input E, input D, output Q);
  gf180mcu_fd_sc_mcu7t5v0__latq_1 _TECHMAP_REPLACE_ (.E(E), .D(D), .Q(Q));
endmodule

module \$_DLATCH_N_ (input E, input D, output Q);
  gf180mcu_fd_sc_mcu7t5v0__latq_1 _TECHMAP_REPLACE_ (.E(!E), .D(D), .Q(Q));
endmodule
