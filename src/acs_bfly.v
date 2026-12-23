`default_nettype none

// Radix-2 butterfly: two add-compare-selects on the metrics of one state pair.
//
// Both generators tap the first and the last register bit, so the symbol on a
// branch and its complement are the only two in a butterfly. With the metrics
// kept in place (pm_mem) each result either stays with the metric at its own
// address (branch symbol e, cost bm_e) or takes the partner's (symbol ~e, cost
// bm_n). dec = 1: the partner's was smaller. The address itself wins ties.
//
// delta is the minimum over all metrics being read; it is subtracted from
// everything written. The minimum itself follows a branch of cost at most
// (bm_e + bm_n)/2, so delta never needs more bits than one soft magnitude.
module acs_bfly #(
    parameter int W  = 5,    // metric
    parameter int BW = 3,    // branch cost
    parameter int DW = 2     // delta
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
  wire [W:0] own0 = {1'b0, pm0} + (W+1)'(bm_e);
  wire [W:0] oth0 = {1'b0, pm1} + (W+1)'(bm_n);
  wire [W:0] own1 = {1'b0, pm1} + (W+1)'(bm_e);
  wire [W:0] oth1 = {1'b0, pm0} + (W+1)'(bm_n);
  assign dec0 = oth0 < own0;
  assign dec1 = oth1 < own1;
  assign nx0  = W'((dec0 ? oth0 : own0) - (W+1)'(delta));
  assign nx1  = W'((dec1 ? oth1 : own1) - (W+1)'(delta));
endmodule

`default_nettype wire
