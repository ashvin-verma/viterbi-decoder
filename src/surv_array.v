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
// per row, all on one write pulse (vit_pulse: the first half of the write cycle).
// The rule of vit_tech.v then reads: the write digits come from flops that do
// not change on the edge that starts the write cycle nor on the falling edge
// inside it; they may change on the edge that ends it. d may change on the
// edge that starts the write cycle and must hold until the edge that ends it.
// The row decode is a product of the two one-hot digits.
//
// No net is loaded by a whole row. A row is cut into pieces of at most SEG_W
// bits for the write, each with its own enable gate (the gate of its
// vit_word), and into pieces of at most SEG_R bits for the read, each with
// its own read-select gate (vit_and2, a gate synthesis keeps). With one gate
// per row the enable and the read select have W loads each, and the layout
// flow repaired every one of them with 4 to 8 buffers (measured on GF180 at 24
// rows of 64: 297 buffers, about 10k um2, on 48 nets). The placer keeps the
// columns together, not the rows, so a piece's net also runs from column to
// column: 8 enable pins of the GF180 latch (0.08 pF) and 14 read gates
// (0.07 pF) leave room for that wire under the flow's 0.16 pF a net; 14
// enable pins did not (every piece got a buffer). The nets that still reach
// every row are the write pulse, the digits and d.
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
    parameter int SEG_W = 8,                             // most bits on one enable gate
    parameter int SEG_R = 14,                            // most bits on one read-select gate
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

  // pieces of a row: the first W % N are one bit longer
  localparam int NW = (W + SEG_W - 1) / SEG_W;
  localparam int NR = (W + SEG_R - 1) / SEG_R;

  wire [ROWS*W-1:0] gated;
  genvar r, s;
  generate
    for (r = 0; r < ROWS; r = r + 1) begin : g_row
      wire         w_sel = w_hi[r / NL] & w_lo[r % NL];
      wire [W-1:0] bits;
      for (s = 0; s < NW; s = s + 1) begin : g_ws
        localparam int LO = s * (W / NW) + ((s < W % NW) ? s : (W % NW));
        localparam int SW = W / NW + ((s < W % NW) ? 1 : 0);
        vit_word #(.W(SW)) u_w (
          .clk(clk), .pulse(pulse), .sel(w_sel), .d(d[LO +: SW]), .q(bits[LO +: SW])
        );
      end
      for (s = 0; s < NR; s = s + 1) begin : g_rs
        localparam int LO = s * (W / NR) + ((s < W % NR) ? s : (W % NR));
        localparam int SW = W / NR + ((s < W % NR) ? 1 : 0);
        wire r_sel;
        vit_and2 u_rs (.a(r_hi[r / NL]), .b(r_lo[r % NL]), .z(r_sel));
        assign gated[r*W + LO +: SW] = bits[LO +: SW] & {SW{r_sel}};
      end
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
