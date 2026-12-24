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
// Drivers. One gate per row for the write (the u_en of its vit_word) and one
// for the read, each with its own drivers for pieces of at most SEG_W and SEG_R
// bits next to their loads. So the nets that reach every row are the write
// pulse and the data bits, one load a row, and the digits, one load for each
// row they take part in. Why not leave it to the layout flow (measured on the
// 2x2 GF180 build, 24 rows, slow corner): with W loads on a row's enable and
// on its read select, repair put a buffer or more on every one, 5k um2 in all,
// and a data bit driven by a drive-2 latch had edges of 4 to 8 ns.
// d should come from outputs of drive 4: 33 rows are 0.15 pF of pins. SEG_D
// splits the rows between d and further drivers, for more rows than that.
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
    parameter int SEG_W = 12,                            // most bits on one enable driver
    parameter int SEG_R = 14,                            // most bits on one read-select driver
    parameter int SEG_D = 36,                            // most rows on one driver of a data bit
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
  // one-hot digits, each line with a driver: its rows can be anywhere
  wire [NL-1:0] w_lo, r_lo;
  wire [NH-1:0] w_hi, r_hi;
  wire [2*(NL+NH)-1:0] dig = {NL'(1) << wr_lo, NL'(1) << rd_lo, NH'(1) << wr_hi, NH'(1) << rd_hi};
  genvar i_d;
  generate
    for (i_d = 0; i_d < 2*(NL+NH); i_d = i_d + 1) begin : g_dig
      wire z;
      vit_buf u_b (.a(dig[i_d]), .z(z));
      if (i_d < NH)             begin : g_rh assign r_hi[i_d]             = z; end
      else if (i_d < 2*NH)      begin : g_wh assign w_hi[i_d - NH]        = z; end
      else if (i_d < 2*NH + NL) begin : g_rl assign r_lo[i_d - 2*NH]      = z; end
      else                      begin : g_wl assign w_lo[i_d - 2*NH - NL] = z; end
    end
  endgenerate

  wire pulse;
  vit_pulse #(.BIG(ROWS > 16)) u_p (.clk(clk), .en(wr_en), .pulse(pulse));

  // pieces of a row for the read: the first W % NR are one bit longer
  localparam int NR = (W + SEG_R - 1) / SEG_R;

  // The first share of the rows hangs on d itself, every further one has a
  // buffer of its own per bit.
  localparam int ND = (ROWS + SEG_D - 1) / SEG_D;
  localparam int RD = (ROWS + ND - 1) / ND;              // rows in a share
  wire [ND*W-1:0] dc;
  assign dc[W-1:0] = d;
  genvar r, s;
  generate
    for (r = 1; r < ND; r = r + 1) begin : g_dc
      for (s = 0; s < W; s = s + 1) begin : g_b
        vit_buf #(.DRIVE(4)) u_d (.a(d[s]), .z(dc[r*W + s]));
      end
    end
  endgenerate

  wire [ROWS*W-1:0] gated;
  generate
    for (r = 0; r < ROWS; r = r + 1) begin : g_row
      wire [W-1:0] bits;
      vit_word #(.W(W), .SEG(SEG_W)) u_w (
        .clk(clk), .pulse(pulse), .sel(w_hi[r / NL] & w_lo[r % NL]), .d(dc[(r / RD)*W +: W]), .q(bits)
      );
      wire         r_row;
      vit_and2 u_ra (.a(r_hi[r / NL]), .b(r_lo[r % NL]), .z(r_row));
      for (s = 0; s < NR; s = s + 1) begin : g_rs
        localparam int LO = s * (W / NR) + ((s < W % NR) ? s : (W % NR));
        localparam int SW = W / NR + ((s < W % NR) ? 1 : 0);
        wire r_sel;
        vit_buf #(.DRIVE(3)) u_rb (.a(r_row), .z(r_sel));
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
