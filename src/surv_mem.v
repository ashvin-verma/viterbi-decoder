`default_nettype none

// Survivor memory: ROWS = Q*M rows of S = 2^M decisions, latch words written a
// row at a time, one bit read per clock at (row, address).
//
// Rows are named by a digit pair {q, p}, p = 0..M-1: p is also the rotation of
// the state addresses in that row (see viterbi_core_ip), so one counter does
// for both, and the row decode is a product of two small one-hot codes.
module surv_mem #(
    parameter int M  = 6,
    parameter int Q  = 5,
    parameter int S  = 1 << M
) (
    input  wire          clk,
    input  wire          wr_en,     // write `row` in the next cycle
    input  wire [Q-1:0]  wq_oh,     // one-hot digits of the row to write
    input  wire [M-1:0]  wp_oh,
    input  wire [S-1:0]  row,
    input  wire [Q-1:0]  rq_oh,     // one-hot digits of the row to read
    input  wire [M-1:0]  rp_oh,
    input  wire [M-1:0]  rd_addr,
    output wire          rd_bit
);
  wire pulse;
  vit_pulse u_p (.clk(clk), .en(wr_en), .pulse(pulse));

  wire [S-1:0]   st_oh = S'(1) << rd_addr;
  wire [Q*M-1:0] hit;
  genvar q, p;
  generate
    for (q = 0; q < Q; q = q + 1) begin : g_q
      for (p = 0; p < M; p = p + 1) begin : g_p
        wire [S-1:0] bits;
        vit_word #(.W(S)) u_w (
          .clk(clk), .pulse(pulse), .sel(wq_oh[q] & wp_oh[p]), .d(row), .q(bits)
        );
        assign hit[q*M + p] = |(bits & st_oh) & rq_oh[q] & rp_oh[p];
      end
    end
  endgenerate
  assign rd_bit = |hit;
endmodule

`default_nettype wire
