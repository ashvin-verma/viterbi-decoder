// Add-compare-select with modulo (wrapping) path metrics.
//
// Metrics are never normalized or saturated: they wrap mod 2^Wm and are
// compared through the sign of their difference. That is exact as long as the
// two candidates lie within 2^(Wm-1) of each other. For hard decisions the
// stored metrics are spread over at most M*RATE (every state is reachable
// from the best one in M steps, at most RATE per step) and the two branch
// metrics move the candidates at most RATE further apart, so the condition
// is 2^(Wm-1) > RATE*K: Wm=5 for K=7 rate 1/2 (16 > 14).
//
// force0 takes predecessor 0 whatever the metrics say (start-up, see
// viterbi_core).
module acs_core #(
    parameter int Wm = 5,
    parameter int Wb = 2
) (
    input  logic [Wm-1:0] pm0,
    input  logic [Wm-1:0] pm1,
    input  logic [Wb-1:0] bm0,
    input  logic [Wb-1:0] bm1,
    input  logic          force0,
    output logic [Wm-1:0] pm_out,
    output logic          surv
);

logic [Wm-1:0] metric0, metric1, diff;

assign metric0 = pm0 + Wm'(bm0);
assign metric1 = pm1 + Wm'(bm1);
assign diff    = metric1 - metric0;

// metric1 < metric0 (strictly): p0 wins ties
assign surv    = diff[Wm-1] & ~force0;
assign pm_out  = surv ? metric1 : metric0;

endmodule
