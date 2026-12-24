`default_nettype none

// Storage primitives of the in-place decoder core, one place for everything
// that depends on the technology. Four cells:
//   vit_pulse  one write pulse in the cycle after `en` was high
//   vit_word   a W-bit word written by (pulse & sel)
//   vit_buf    a buffer that synthesis keeps: the driver of a net with many loads
//   vit_and2   an AND gate that synthesis keeps, for a select that crosses a row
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

module vit_pulse #(
    parameter bit BIG = 1'b0            // 1: a driver of its own, for more than about 16 words
) (
    input  wire clk,
    input  wire en,
    output wire pulse
);
  reg a;
  always_ff @(posedge clk) a <= en;
`ifdef VIT_HALF_PULSE
  reg b;
  always_ff @(negedge clk) b <= a;
  generate
    if (BIG) begin : g_big
      vit_buf #(.DRIVE(4)) u_b (.a(a & ~b), .z(pulse));
    end else begin : g_plain
      assign pulse = a & ~b;
    end
  endgenerate
`else
  assign pulse = a;
`endif
endmodule

// A buffer that stays where it is put. Synthesis keeps no buffers of its own
// and merges equal nets into one with all their loads; the layout flow then
// repairs that net after placement, with more and smaller cells. In the
// survivor memory the drivers are therefore part of the structure.
// Drive: at the slow corner of the GF180 build (125 C, 3.0 V) an edge stays
// under the flow's 3 ns up to 0.065 pF for each unit of drive (the library's
// tables: 0.065, 0.13, 0.20, 0.265 pF for drive 1 to 4), and a minimum NOR
// does half of drive 1. The enable pin of a latch is 0.010 pF, its data pin
// 0.0046 pF, and routed wire is about 0.3 fF/um, several times what the flow
// assumes when it repairs.
module vit_buf #(
    parameter int DRIVE = 2             // 1 to 4
) (
    input  wire a,
    output wire z
);
`ifdef VITERBI_GF180
  generate
    if (DRIVE >= 4) begin : g_x4
      gf180mcu_fd_sc_mcu7t5v0__buf_4 u_g (.I(a), .Z(z));
    end else if (DRIVE == 3) begin : g_x3
      gf180mcu_fd_sc_mcu7t5v0__buf_3 u_g (.I(a), .Z(z));
    end else if (DRIVE == 2) begin : g_x2
      gf180mcu_fd_sc_mcu7t5v0__buf_2 u_g (.I(a), .Z(z));
    end else begin : g_x1
      gf180mcu_fd_sc_mcu7t5v0__buf_1 u_g (.I(a), .Z(z));
    end
  endgenerate
`elsif VITERBI_SKY130
  generate
    // Drive 3 becomes buf_4: the library has no buf_3, and its edge limit
    // (0.75 ns) leaves buf_2 too weak for a piece of a row (measured).
    if (DRIVE >= 3) begin : g_x4
      sky130_fd_sc_hd__buf_4 u_g (.A(a), .X(z));
    end else if (DRIVE == 2) begin : g_x2
      sky130_fd_sc_hd__buf_2 u_g (.A(a), .X(z));
    end else begin : g_x1
      sky130_fd_sc_hd__buf_1 u_g (.A(a), .X(z));
    end
  endgenerate
`else
  assign z = a;
`endif
endmodule

module vit_and2 (
    input  wire a,
    input  wire b,
    output wire z
);
`ifdef VITERBI_GF180
  gf180mcu_fd_sc_mcu7t5v0__and2_2 u_g (.A1(a), .A2(b), .Z(z));
`elsif VITERBI_SKY130
  sky130_fd_sc_hd__and2_4 u_g (.A(a), .B(b), .X(z));
`else
  assign z = a & b;
`endif
endmodule

// STRONG, a mask: bits with an output of drive 4, for data that loads every row
// of the survivor memory. On GF180 it is the same latch with the larger output
// stage (mux2_4, 8.8 um2 a bit more; a buffer behind mux2_2 would be 18 to 31),
// so the pins the constraints name stay. The Sky130 library latch has no such
// version and gets a buffer.
//
// SEG: a word of more than SEG bits is written through a driver for each piece
// of at most SEG bits, all behind the word's one gate u_en. So the pulse and
// the select have one load per word, however wide it is.
//
// The names u_en and u_l are in project_v2.sdc.
module vit_word #(
    parameter int W = 5,
    parameter logic [W-1:0] STRONG = '0,
    parameter int SEG = 8
) (
    input  wire         clk,
    input  wire         pulse,
    input  wire         sel,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
`ifdef VIT_HALF_PULSE
  localparam int NP = (W + SEG - 1) / SEG;       // pieces: the first W % NP are one bit longer
  wire         en_w;                             // the word's enable
  wire [W-1:0] en;                               // each bit's: its piece's driver
  wire         _unused = clk;
  genvar b, s;
  generate
    if (NP > 1) begin : g_pieces
      for (s = 0; s < NP; s = s + 1) begin : g_p
        localparam int LO = s * (W / NP) + ((s < W % NP) ? s : (W % NP));
        localparam int SW = W / NP + ((s < W % NP) ? 1 : 0);
        wire e;
        vit_buf #(.DRIVE((SEG > 8) ? 3 : 2)) u_eb (.a(en_w), .z(e));
        assign en[LO +: SW] = {SW{e}};
      end
    end else begin : g_one
      assign en = {W{en_w}};
    end
  endgenerate

`ifdef VITERBI_GF180
  // mux2_2 with its output fed back: a static latch, transparent while S is
  // high, 32.9 um2 against 43.9 for latq_1. The same circuit, enable gate and
  // polarity as the survivor bits of the first chip (survivor_latch.v).
  gf180mcu_fd_sc_mcu7t5v0__and2_2 u_en (.A1(pulse), .A2(sel), .Z(en_w));
  generate
    for (b = 0; b < W; b = b + 1) begin : g_bit
      if (STRONG[b]) begin : g_x4
        gf180mcu_fd_sc_mcu7t5v0__mux2_4 u_l (.I0(q[b]), .I1(d[b]), .S(en[b]), .Z(q[b]));
      end else begin : g_x2
        gf180mcu_fd_sc_mcu7t5v0__mux2_2 u_l (.I0(q[b]), .I1(d[b]), .S(en[b]), .Z(q[b]));
      end
    end
  endgenerate
`elsif VITERBI_SKY130
  // and2_2: twice the drive of and2_1 with the same input load on the pulse.
  sky130_fd_sc_hd__and2_2 u_en (.A(pulse), .B(sel), .X(en_w));
  generate
    for (b = 0; b < W; b = b + 1) begin : g_bit
`ifdef VITERBI_SKY130_MUXLATCH
      // mux2_1 with its output fed back, the GF180 circuit: 11.3 um2 against
      // 15.0. The cell is two clocked inverters on one node and an output
      // inverter, and while S and its inverse overlap only the pull-ups or
      // only the pull-downs of both can conduct. Not proven in silicon.
      // Pins for the constraints: A1 data, S enable (A0 is the feedback).
      if (STRONG[b]) begin : g_x4
        sky130_fd_sc_hd__mux2_4 u_l (.A0(q[b]), .A1(d[b]), .S(en[b]), .X(q[b]));
      end else begin : g_x1
        sky130_fd_sc_hd__mux2_1 u_l (.A0(q[b]), .A1(d[b]), .S(en[b]), .X(q[b]));
      end
`else
      if (STRONG[b]) begin : g_x4
        wire q_l;
        sky130_fd_sc_hd__dlxtp_1 u_l (.D(d[b]), .GATE(en[b]), .Q(q_l));
        vit_buf #(.DRIVE(4)) u_b (.a(q_l), .z(q[b]));
      end else begin : g_x1
        sky130_fd_sc_hd__dlxtp_1 u_l (.D(d[b]), .GATE(en[b]), .Q(q[b]));
      end
`endif
    end
  endgenerate
`else   // VITERBI_LATCH
  assign en_w = pulse & sel;
  generate
    for (b = 0; b < W; b = b + 1) begin : g_bit
      wire  e_b = en[b];
      wire  d_b = d[b];
      logic q_l;
      always_latch if (e_b) q_l = d_b;
      assign q[b] = q_l;
    end
  endgenerate
`endif

`else   // flops
  reg [W-1:0] q_r;
  always_ff @(posedge clk) if (pulse & sel) q_r <= d;
  assign q = q_r;
`endif
endmodule

`default_nettype wire
