// Behavioral model of the GF180 clock-gating cell, for RTL simulation of
// pm_shift.v with VITERBI_ICG (gate-level tests use the PDK's own model).
// Same function as the PDK model: enable latched while CLK is low, Q = CLK & latched E.
`timescale 1ns / 1ps
module gf180mcu_fd_sc_mcu7t5v0__icgtp_1 (input wire CLK, input wire E, input wire TE, output wire Q);
  reg en_l;
  always @(CLK or E or TE) if (!CLK) en_l = E | TE;
  assign Q = CLK & en_l;
endmodule
