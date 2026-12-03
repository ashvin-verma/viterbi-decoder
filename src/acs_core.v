// Add-compare-select on path metrics that are kept small by subtraction.
//
// Every metric a sweep writes has `delta` subtracted: the smallest metric of
// the bank the sweep reads, i.e. the minimum the sweep before it stored. So
// the stored metrics are the true ones minus the previous symbol's minimum.
// For hard decisions the true metrics of one symbol are spread over at most
// RATE*M (every state is reachable in M steps from the best state M symbols
// back, at most RATE per step), and a new metric is at most RATE above the
// largest old one, so what is stored lies in [0, RATE*K]: it fits when
// 2^Wm > RATE*K (Wm=4 for K=7 rate 1/2, 16 > 14). The two candidate sums take
// one bit more. Nothing wraps or saturates, the compare is a plain unsigned
// one, and the decisions are those of unbounded metrics.
//
// force0 takes predecessor 0 whatever the metrics say (start-up, see
// viterbi_core).
module acs_core #(
    parameter int Wm = 4,
    parameter int Wb = 2
) (
    input  logic [Wm-1:0] pm0,
    input  logic [Wm-1:0] pm1,
    input  logic [Wb-1:0] bm0,
    input  logic [Wb-1:0] bm1,
    input  logic [Wm-1:0] delta,    // smallest metric in the bank being read
    input  logic          force0,
    output logic [Wm-1:0] pm_out,
    output logic          surv
);

logic [Wm:0] metric0, metric1, sel;

assign metric0 = {1'b0, pm0} + (Wm+1)'(bm0);
assign metric1 = {1'b0, pm1} + (Wm+1)'(bm1);

// metric1 < metric0 (strictly): p0 wins ties
assign surv    = (metric1 < metric0) & ~force0;
assign sel     = surv ? metric1 : metric0;
assign pm_out  = Wm'(sel - {1'b0, delta});

endmodule
