`default_nettype none

// Storage primitives of the in-place decoder core, one place for everything
// that depends on the technology. Three cells:
//   vit_pulse  one write pulse in the cycle after `en` was high
//   vit_word   a W-bit word written by (pulse & sel)
//   vit_and2   an AND gate that synthesis keeps: a local copy of a select
//
// Latch builds (VITERBI_GF180, VITERBI_SKY130, VITERBI_LATCH = generic model):
// the pulse is the first half of that cycle, and a word is transparent while
// its enable gate is high. The pulse is made of two flop outputs, a on the
// rising and b on the falling edge of clk: a & ~b. The two never change
// together, so the pulse has no glitches, and the clock itself drives nothing
// but flops (a pulse cut out of clk by a clock gate would put the clock tree
// into the latch loops; OpenROAD's clock-tree synthesis does not come back
// from there). en must not be high in two cycles running.
//
// The rule for every user, which makes the writes safe without timing
// analysis on the latch enables:
//   * sel comes from flops that do not change on the edge the pulse starts at
//     nor before the next rising edge: settled a cycle before the pulse and
//     held for half a cycle after it.
//   * d comes from flops that may change on the edge the pulse starts at (the
//     latch follows) and hold until the next rising edge, half a cycle after
//     the pulse.
//
// Default (FPGA, plain simulation): flops with a clock enable. The pulse is the
// registered enable and the word is written at the end of that cycle. Nothing
// may read a word in the cycle it is written, so both builds behave the same.

`ifdef VITERBI_GF180
  `define VIT_HALF_PULSE
`elsif VITERBI_SKY130
  `define VIT_HALF_PULSE
`elsif VITERBI_LATCH
  `define VIT_HALF_PULSE
`endif

module vit_pulse (
    input  wire clk,
    input  wire en,
    output wire pulse
);
  reg a;
  always_ff @(posedge clk) a <= en;
`ifdef VIT_HALF_PULSE
  reg b;
  always_ff @(negedge clk) b <= a;
  assign pulse = a & ~b;
`else
  assign pulse = a;
`endif
endmodule

// A 2-input AND that stays one gate with its own output net. Synthesis would
// merge equal selects into one net with all their loads, and the layout flow
// would then buffer that net; a gate next to each group of loads is smaller.
// (Sky130: and2_1 may drive 0.158 pF, and with 14 loads and the wire between
// them the flow gave every one a buffer; and2_2 is 1.25 um2 more.)
module vit_and2 (
    input  wire a,
    input  wire b,
    output wire z
);
`ifdef VITERBI_GF180
  gf180mcu_fd_sc_mcu7t5v0__and2_1 u_g (.A1(a), .A2(b), .Z(z));
`elsif VITERBI_SKY130
  sky130_fd_sc_hd__and2_2 u_g (.A(a), .B(b), .X(z));
`else
  assign z = a & b;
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
      // Pins for the constraints: A1 data, S enable (A0 is the feedback).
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
