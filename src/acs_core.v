// Add-compare-select with modulo (wrapping) path metrics.
//
// Metrics are never normalized or saturated: they wrap mod 2^Wm and are
// compared through the sign of their difference. That is exact as long as all
// live metrics lie within 2^(Wm-1) of each other. For hard decisions the
// spread is at most M*max_bm (every state is reachable from the best one in M
// steps), e.g. 12 for K=7 rate 1/2, so Wm=6 has a 2x margin.
module acs_core #(
    parameter int Wm = 6,
    parameter int Wb = 2
) (
    input  logic [Wm-1:0] pm0,
    input  logic [Wm-1:0] pm1,
    input  logic [Wb-1:0] bm0,
    input  logic [Wb-1:0] bm1,
    output logic [Wm-1:0] pm_out,
    output logic          surv
);

logic [Wm-1:0] metric0, metric1, diff;

assign metric0 = pm0 + Wm'(bm0);
assign metric1 = pm1 + Wm'(bm1);
assign diff    = metric1 - metric0;

// metric1 < metric0 (strictly): p0 wins ties
assign surv    = diff[Wm-1];
assign pm_out  = surv ? metric1 : metric0;

endmodule
