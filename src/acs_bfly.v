`default_nettype none

// Radix-2 butterfly: two add-compare-selects on the metrics of one state pair.
//
// Both generators tap the first and the last register bit, so the symbol on a
// branch and its complement are the only two in a butterfly. With the metrics
// kept in place (pm_mem) each result either stays with the metric at its own
// address (branch symbol e, cost bm_e) or takes the partner's (symbol ~e, cost
// bm_n). dec = 1: the partner's was smaller. The address itself wins ties:
//     dec0 = pm1 + bm_n < pm0 + bm_e  <=>    pm1 - pm0  < bm_e - bm_n
//     dec1 = pm0 + bm_n < pm1 + bm_e  <=>  -(pm1 - pm0) < bm_e - bm_n
// so one subtraction of metrics serves both compares, and only the winner is
// added up.
//
// delta is the minimum over all metrics being read; it is subtracted from
// everything written. The minimum itself follows a branch of cost at most
// (bm_e + bm_n)/2, so delta never needs more bits than one soft magnitude.
// A winner is never less than delta, so nothing goes below 0. SAT = 0: the user
// picks W so that nothing goes above. SAT = 1: a result of 2^W or more is
// written as 2^W - 1 (see viterbi_core_ip for what that costs). It must happen
// here, before the result flops: the latch memory wants its data from flops,
// and the all-ones word is never mistaken for a minimum.
module acs_bfly #(
    parameter int W  = 5,    // metric
    parameter int BW = 3,    // branch cost
    parameter int DW = 2,    // delta
    parameter bit TIE0 = 1'b0, // 1: the bank 0 word (pm0) wins the ties of both compares
    parameter bit SAT = 1'b0 // saturate at 2^W - 1; needs 2^W >= 2 * (largest delta)
) (
    input  wire [W-1:0]  pm0,
    input  wire [W-1:0]  pm1,
    input  wire [BW-1:0] bm_e,
    input  wire [BW-1:0] bm_n,
    input  wire [DW-1:0] delta,
    output wire [W-1:0]  nx0,
    output wire [W-1:0]  nx1,
    output wire          dec0,
    output wire          dec1
);
  wire signed [W:0]  diff = $signed({1'b0, pm1}) - $signed({1'b0, pm0});
  wire signed [BW:0] lim  = $signed({1'b0, bm_e}) - $signed({1'b0, bm_n});
  assign dec0 = diff < lim;
  assign dec1 = TIE0 ? (diff >= -lim) : (diff > -lim);

  // branch cost less delta, modulo 2^(W+1). The sum is 0 .. 2^W - 1 + 2 * MAG,
  // less than 2^(W+1), so its bit W alone says that it does not fit.
  wire [W:0] add_e = (W+1)'(bm_e) - (W+1)'(delta);
  wire [W:0] add_n = (W+1)'(bm_n) - (W+1)'(delta);
  wire [W:0] sum0  = {1'b0, dec0 ? pm1 : pm0} + (dec0 ? add_n : add_e);
  wire [W:0] sum1  = {1'b0, dec1 ? pm0 : pm1} + (dec1 ? add_n : add_e);
  assign nx0 = sum0[W-1:0] | {W{SAT & sum0[W]}};
  assign nx1 = sum1[W-1:0] | {W{SAT & sum1[W]}};
endmodule

`default_nettype wire
