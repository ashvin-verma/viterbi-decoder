`default_nettype none

// Storage primitives of the in-place decoder core, one place for everything
// that depends on the technology. Two cells:
//   vit_pulse  one write pulse in the cycle after `en` was high
//   vit_word   a W-bit word written by (pulse & sel)
//
// Latch builds (VITERBI_GF180, VITERBI_SKY130, VITERBI_LATCH = generic model):
// the pulse is the high phase of clk, from an integrated clock gate, so it has
// no glitches. A word is transparent while its enable gate is high. The rule
// for every user, which makes the writes safe without timing analysis on the
// latch enables:
//   * sel comes from flops that do not change on the edge the pulse starts at
//     nor before the next edge after it: settled a cycle before the pulse and
//     held for half a cycle after it.
//   * d comes from flops that may change on the edge the pulse starts at (the
//     latch follows) and hold until the next edge, half a cycle after it.
//
// Default (FPGA, plain simulation): flops with a clock enable. The pulse is the
// registered enable and the word is written at the end of that cycle. Nothing
// may read a word in the cycle it is written, so both builds behave the same.

module vit_pulse (
    input  wire clk,
    input  wire en,
    output wire pulse
);
`ifdef VITERBI_GF180
  gf180mcu_fd_sc_mcu7t5v0__icgtp_1 u_icg (.CLK(clk), .E(en), .TE(1'b0), .Q(pulse));
`elsif VITERBI_SKY130
  sky130_fd_sc_hd__dlclkp_1 u_icg (.CLK(clk), .GATE(en), .GCLK(pulse));
`elsif VITERBI_LATCH
  logic en_l;
  always_latch if (!clk) en_l = en;
  assign pulse = clk & en_l;
`else
  reg en_q;
  always_ff @(posedge clk) en_q <= en;
  assign pulse = en_q;
`endif
endmodule

module vit_word #(
    parameter int W = 5
) (
    input  wire         clk,
    input  wire         pulse,
    input  wire         sel,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
`ifdef VITERBI_GF180
  // mux2_2 with its output fed back: a static latch, transparent while S is
  // high, 32.9 um2 against 43.9 for latq_1. The same circuit, enable gate and
  // polarity as the survivor bits of the first chip (survivor_latch.v).
  wire en;
  gf180mcu_fd_sc_mcu7t5v0__and2_1 u_en (.A1(pulse), .A2(sel), .Z(en));
  genvar b;
  generate
    for (b = 0; b < W; b = b + 1) begin : g_bit
      gf180mcu_fd_sc_mcu7t5v0__mux2_2 u_l (.I0(q[b]), .I1(d[b]), .S(en), .Z(q[b]));
    end
  endgenerate
  wire _unused = clk;
`elsif VITERBI_SKY130
  wire en;
  sky130_fd_sc_hd__and2_1 u_en (.A(pulse), .B(sel), .X(en));
  genvar b;
  generate
    for (b = 0; b < W; b = b + 1) begin : g_bit
`ifdef VITERBI_SKY130_MUXLATCH
      // mux2_1 with its output fed back, the GF180 circuit: 11.3 um2 against
      // 15.0. The cell is two clocked inverters on one node and an output
      // inverter, and while S and its inverse overlap only the pull-ups or
      // only the pull-downs of both can conduct. Not proven in silicon.
      sky130_fd_sc_hd__mux2_1 u_l (.A0(q[b]), .A1(d[b]), .S(en), .X(q[b]));
`else
      sky130_fd_sc_hd__dlxtp_1 u_l (.D(d[b]), .GATE(en), .Q(q[b]));
`endif
    end
  endgenerate
  wire _unused = clk;
`elsif VITERBI_LATCH
  wire en = pulse & sel;
  logic [W-1:0] q_l;
  always_latch if (en) q_l = d;
  assign q = q_l;
  wire _unused = clk;
`else
  reg [W-1:0] q_r;
  always_ff @(posedge clk) if (pulse & sel) q_r <= d;
  assign q = q_r;
`endif
endmodule

`default_nettype wire
