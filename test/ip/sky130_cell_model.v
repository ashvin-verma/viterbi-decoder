// Behavioral models of the Sky130 cells that vit_tech.v instantiates with
// VITERBI_SKY130, for RTL simulation (gate-level tests use the PDK's models).
`timescale 1ns / 1ps
module sky130_fd_sc_hd__dlclkp_1 (input wire CLK, input wire GATE, output wire GCLK);
  reg en_l;
  always @(CLK or GATE) if (!CLK) en_l = GATE;
  assign GCLK = CLK & en_l;
endmodule
module sky130_fd_sc_hd__and2_1 (input wire A, input wire B, output wire X);
  assign X = A & B;
endmodule
module sky130_fd_sc_hd__and2_2 (input wire A, input wire B, output wire X);
  assign X = A & B;
endmodule
module sky130_fd_sc_hd__dlxtp_1 (input wire D, input wire GATE, output reg Q);
  always @(D or GATE) if (GATE) Q = D;
endmodule
// with VITERBI_SKY130_MUXLATCH: the latch is this mux with X fed back to A0
module sky130_fd_sc_hd__mux2_1 (input wire A0, input wire A1, input wire S, output wire X);
  assign X = S ? A1 : A0;
endmodule
