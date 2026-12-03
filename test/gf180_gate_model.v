// Behavioral models of the GF180 gates that survivor_latch.v instantiates with
// VITERBI_SRLATCH, for RTL simulation (gate-level tests use the PDK's models).
`timescale 1ns / 1ps
module gf180mcu_fd_sc_mcu7t5v0__nand2_1 (input wire A1, input wire A2, output wire ZN);
  assign ZN = ~(A1 & A2);
endmodule

module gf180mcu_fd_sc_mcu7t5v0__oai21_1 (input wire A1, input wire A2, input wire B, output wire ZN);
  assign ZN = ~((A1 | A2) & B);
endmodule
