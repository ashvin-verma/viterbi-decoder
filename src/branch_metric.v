`default_nettype none

// Hard-decision branch metrics: Hamming distance between the received symbol
// and the two candidate expected symbols, for any rate 1/RATE.
module branch_metric #(
    parameter int RATE = 2,
    parameter int Wb = $clog2(RATE + 1)
) (
    input  wire [RATE-1:0] rx_sym,
    input  wire [RATE-1:0] exp_sym0,
    input  wire [RATE-1:0] exp_sym1,
    output wire [Wb-1:0] bm0,
    output wire [Wb-1:0] bm1
);

    function automatic [Wb-1:0] popcount(input [RATE-1:0] x);
        integer i;
        begin
            popcount = '0;
            for (i = 0; i < RATE; i = i + 1) popcount = popcount + Wb'(x[i]);
        end
    endfunction

    assign bm0 = popcount(rx_sym ^ exp_sym0);
    assign bm1 = popcount(rx_sym ^ exp_sym1);

endmodule

`default_nettype wire
