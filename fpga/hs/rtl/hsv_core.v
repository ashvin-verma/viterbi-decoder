// =============================================================================
// hsv_core.v -- high-speed K=7 soft-decision Viterbi decoder (CCSDS 171/133)
//
// One trellis step per clock: 64 add-compare-selects, survivor memory in block
// RAM, sliding-window traceback, one decoded bit per step.
//
//   ARCH 0  one stream, plain compare-select-add loop
//   ARCH 1  one stream, speculative add (faster loop, more than twice the LUTs)
//   ARCH 2  two independent streams interleaved through one ACS array
//           (C-slow 2): clock n carries stream n mod 2, so each stream gets
//           clk/2 steps per second and the array runs at twice the clock rate
//           a single-stream loop could reach.
//
// Input, per step (in_valid): two soft code bits, each {hard, mag[2:0]}:
// hard = the more likely code bit, mag = confidence 0..7; mag 0 is an erasure
// (use it for punctured bits). in_s0 is C1 (generator 171), in_s1 is C2
// (generator 133, not inverted: undo the CCSDS inversion of C2 by flipping
// hard). An 8-level (3-bit) quantiser uses mags 1, 3, 5, 7; hard decisions
// use any constant mag.
//
// A stream may skip any of its clocks (in_valid low): its whole state holds.
// Output: out_valid/out_bit exactly 22 clocks after the in_valid that caused
// it, i.e. in the same slot. The bit belongs to the step 4L-1 steps earlier in
// that stream; the first 4L-1 steps of a stream after reset give no output.
//
// rst: synchronous, at least 16 clocks; clears metrics and traceback state of
// all streams. Bit-exact model: fpga/hs/model/hsv_model.cpp.
// =============================================================================
`default_nettype none

module hsv_core #(
    parameter ARCH = 2,
    parameter W    = 8,
    parameter L    = 124,
    parameter AW   = 9,
    parameter COPY = 1,            // ARCH 2: 1 = fastest, 0 = 2048 flip-flops less (see hsv_acs.v)
    parameter LIFO_STYLE = "distributed"
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       in_valid,
    input  wire [3:0] in_s0,
    input  wire [3:0] in_s1,
    output wire       out_valid,
    output wire       out_bit
);
    localparam C = (ARCH == 2) ? 2 : 1;

    (* keep = "true" *) reg rst_a = 1'b1, rst_t = 1'b1;   // copies for ACS / traceback
    reg       i_v = 1'b0;
    reg [3:0] i_s0 = 4'd0, i_s1 = 4'd0;
    reg       c_en = 1'b0, c_clr = 1'b0;
    reg [2:0] k0a = 3'd0, k0b = 3'd0, k1a = 3'd0, k1b = 3'd0;
    always @(posedge clk) begin
        rst_a <= rst; rst_t <= rst;
        i_v <= in_valid; i_s0 <= in_s0; i_s1 <= in_s1;
        // cost of each code bit hypothesis; all zero without a step
        c_en  <= i_v & ~rst_a;
        c_clr <= rst_a;
        k0a <= (i_v &  i_s0[3]) ? i_s0[2:0] : 3'd0;
        k0b <= (i_v & ~i_s0[3]) ? i_s0[2:0] : 3'd0;
        k1a <= (i_v &  i_s1[3]) ? i_s1[2:0] : 3'd0;
        k1b <= (i_v & ~i_s1[3]) ? i_s1[2:0] : 3'd0;
    end

    wire [63:0] dec;
    wire        dec_valid;
    hsv_acs #(.ARCH(ARCH), .W(W), .COPY(COPY)) u_acs (
        .clk(clk), .clr(c_clr), .en(c_en),
        .k0a(k0a), .k0b(k0b), .k1a(k1a), .k1b(k1b),
        .dec(dec), .dec_valid(dec_valid));

    hsv_tb #(.C(C), .L(L), .AW(AW), .LIFO_STYLE(LIFO_STYLE)) u_tb (
        .clk(clk), .rst(rst_t), .in_valid(dec_valid), .in_dec(dec),
        .out_valid(out_valid), .out_bit(out_bit));
endmodule

`default_nettype wire
