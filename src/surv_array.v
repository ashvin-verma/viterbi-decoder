`default_nettype none

// Survivor rows: ROWS words of W bits. One row is written per symbol and one
// whole row is read per clock; the reader picks what it needs from the row
// (surv_unit). Any ROWS, any W: the array knows nothing about the trellis, so
// it also serves as a ROWS x W scratch memory while the decoder is off.
//
// A row is named by two digits, row = hi * NL + lo with lo < NL. The user
// chooses NL: a counter it has anyway can be the low digit (surv_unit uses
// the rotation counter of the core when ROWS is a multiple of K-1).
//
//   wr_en    high in the cycle before the write. The row {wr_hi, wr_lo} takes
//            d in the next cycle; the digits and d are what they are in that
//            cycle.
//   rd_*     q is that row, combinationally. A row may be read from the cycle
//            after its write cycle (not in the write cycle itself).
//
// Latch builds (VITERBI_GF180, VITERBI_SKY130, VITERBI_LATCH): one vit_word
// per row, all on one write pulse (the high phase of clk, from a clock gate).
// The rule of vit_tech.v then reads: the write digits come from flops that do
// not change on the edge that starts the write cycle nor on the falling edge
// inside it; they may change on the edge that ends it. d may change on the
// edge that starts the write cycle and must hold until the edge that ends it.
// The row decode is a product of the two one-hot digits, so a row costs one
// 2-input gate for the write select and one for the read select.
//
// Read: each bit is gated by its row's select and the rows are ORed, i.e. one
// AND term per stored bit, the same count as a state-first read (measured:
// 73.3k um2 both ways for 24 x 64 on GF180), but the row comes out whole,
// which is what a packed row needs.
//
// Default build (FPGA, plain simulation): a memory array, written at the end
// of the write cycle. Synthesis infers distributed RAM: 64 bits x 32 rows is
// 11 RAM32M on a 7-series part instead of 1536 flops and their read mux.
module surv_array #(
    parameter int ROWS = 24,
    parameter int W    = 64,
    parameter int NL   = 8,                              // radix of the low digit
    parameter int LW   = (NL > 1) ? $clog2(NL) : 1,
    parameter int NH   = (ROWS + NL - 1) / NL,
    parameter int HW   = (NH > 1) ? $clog2(NH) : 1
) (
    input  wire          clk,
    input  wire          wr_en,
    input  wire [LW-1:0] wr_lo,
    input  wire [HW-1:0] wr_hi,
    input  wire [W-1:0]  d,
    input  wire [LW-1:0] rd_lo,
    input  wire [HW-1:0] rd_hi,
    output wire [W-1:0]  q
);
`ifdef VITERBI_GF180
  `define SURV_ARRAY_LATCH
`elsif VITERBI_SKY130
  `define SURV_ARRAY_LATCH
`elsif VITERBI_LATCH
  `define SURV_ARRAY_LATCH
`endif

`ifdef SURV_ARRAY_LATCH
  wire [NL-1:0] w_lo = NL'(1) << wr_lo;
  wire [NL-1:0] r_lo = NL'(1) << rd_lo;
  wire [NH-1:0] w_hi = NH'(1) << wr_hi;
  wire [NH-1:0] r_hi = NH'(1) << rd_hi;

  wire pulse;
  vit_pulse u_p (.clk(clk), .en(wr_en), .pulse(pulse));

  wire [ROWS*W-1:0] gated;
  genvar r;
  generate
    for (r = 0; r < ROWS; r = r + 1) begin : g_row
      wire [W-1:0] bits;
      vit_word #(.W(W)) u_w (
        .clk(clk), .pulse(pulse), .sel(w_hi[r / NL] & w_lo[r % NL]), .d(d), .q(bits)
      );
      assign gated[r*W +: W] = bits & {W{r_hi[r / NL] & r_lo[r % NL]}};
    end
  endgenerate

  reg [W-1:0] o;
  integer i;
  always @* begin
    o = '0;
    for (i = 0; i < ROWS; i = i + 1) o = o | gated[i*W +: W];
  end
  assign q = o;
`else
  reg          wr_q;
  reg [W-1:0]  mem [0:(NH << LW)-1];
  always_ff @(posedge clk) begin
    wr_q <= wr_en;
    if (wr_q) mem[{wr_hi, wr_lo}] <= d;
  end
  assign q = mem[{rd_hi, rd_lo}];
`endif
endmodule

`default_nettype wire
