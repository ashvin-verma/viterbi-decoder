// Out-of-context wrappers: the module under test behind a BUFG, so that clock
// skew, the clock buffer's pulse-width limit and the routing to and from the
// block's own I/O registers are what they would be in a real design.
`default_nettype none
module ooc_hsv_core #(
    parameter ARCH = 2,
    parameter W    = 8,
    parameter L    = 124,
    parameter AW   = 9,
    parameter LIFO_STYLE = "distributed"
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       in_valid,
    input  wire [3:0] in_s0,
    input  wire [3:0] in_s1,
    output wire       out_valid,
    output wire       out_bit
);
    wire gclk;
    BUFG u_bufg (.I(clk), .O(gclk));
    hsv_core #(.ARCH(ARCH), .W(W), .L(L), .AW(AW), .LIFO_STYLE(LIFO_STYLE)) u (
        .clk(gclk), .rst(rst), .in_valid(in_valid), .in_s0(in_s0), .in_s1(in_s1),
        .out_valid(out_valid), .out_bit(out_bit));
endmodule
`default_nettype wire
