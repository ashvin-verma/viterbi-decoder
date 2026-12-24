// Behavioral models of the GF180 gates that survivor_latch.v instantiates with
// VITERBI_MUXLATCH or VITERBI_SRLATCH, for RTL simulation (gate-level tests use
// the PDK's models).
`timescale 1ns / 1ps
module gf180mcu_fd_sc_mcu7t5v0__nand2_1 (input wire A1, input wire A2, output wire ZN);
  assign ZN = ~(A1 & A2);
endmodule

module gf180mcu_fd_sc_mcu7t5v0__oai21_1 (input wire A1, input wire A2, input wire B, output wire ZN);
  assign ZN = ~((A1 | A2) & B);
endmodule

module gf180mcu_fd_sc_mcu7t5v0__and2_1 (input wire A1, input wire A2, output wire Z);
  assign Z = A1 & A2;
endmodule

module gf180mcu_fd_sc_mcu7t5v0__and2_2 (input wire A1, input wire A2, output wire Z);
  assign Z = A1 & A2;
endmodule

// Same three product terms as the PDK model: the I0 & I1 term keeps Z steady
// when S changes with both inputs equal, which is what lets the cell hold its
// own output (Z wired back to I0). The delay is inertial, as a gate's is: S
// can go up and down again in zero time (a word select that moves under its
// write pulse, as an asynchronous reset makes it), and without a delay the
// zero-width pulse that lets into the loop runs round it for ever, with the
// simulator stuck at that time.
module gf180mcu_fd_sc_mcu7t5v0__mux2_2 (input wire I0, input wire I1, input wire S, output wire Z);
  assign #0.01 Z = (I0 & I1) | (~S & I0) | (S & I1);
endmodule

// The same cell at drive 4 (vit_word's STRONG bits): the same loop, the same delay.
module gf180mcu_fd_sc_mcu7t5v0__mux2_4 (input wire I0, input wire I1, input wire S, output wire Z);
  assign #0.01 Z = (I0 & I1) | (~S & I0) | (S & I1);
endmodule

module gf180mcu_fd_sc_mcu7t5v0__buf_1 (input wire I, output wire Z);
  assign Z = I;
endmodule

module gf180mcu_fd_sc_mcu7t5v0__buf_2 (input wire I, output wire Z);
  assign Z = I;
endmodule

module gf180mcu_fd_sc_mcu7t5v0__buf_3 (input wire I, output wire Z);
  assign Z = I;
endmodule

module gf180mcu_fd_sc_mcu7t5v0__buf_4 (input wire I, output wire Z);
  assign Z = I;
endmodule
