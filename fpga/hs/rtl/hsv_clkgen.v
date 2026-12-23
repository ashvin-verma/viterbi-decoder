// =============================================================================
// hsv_clkgen.v -- the two fast clocks from the bus clock (MMCM, BUFGCE)
//
//   f(VCO) = f(aclk) * MULT           600 .. 1200 MHz at speed grade -1
//   clk_b  = f(VCO) / DIV_B           BER lanes (integer divider)
//   clk_r  = f(VCO) / DIV_R           receive chain (steps of 1/8)
//
// A clock is let through while en_* is high. The buffer that does it wants
// its enable steady around the rising edge at its input, and a flop on the
// buffered clock is some 2 ns late against that: the enable comes from flops
// on the inverted clock and changes in the middle of the period
// (scripts/full_timing.tcl has the matching two-cycle constraint).
// SIM: behavioural clocks for simulation without the Xilinx library.
// =============================================================================
`default_nettype none

module hsv_clkgen #(
    parameter real ACLK_NS = 20.0,
    parameter real MULT    = 21.0,
    parameter integer DIV_B = 3,
    parameter real DIV_R   = 3.0
) (
    input  wire aclk,
    input  wire rst,
    output wire locked,
    input  wire en_b,
    input  wire en_r,
    output wire clk_b,
    output wire clk_r
);
`ifdef SIM
    reg cb = 1'b0, cr = 1'b0, lk = 1'b0;
    reg qb = 1'b0, qr = 1'b0;
    always #(ACLK_NS * DIV_B / MULT / 2.0) cb = ~cb;
    always #(ACLK_NS * DIV_R / MULT / 2.0) cr = ~cr;
    always @(posedge aclk or posedge rst) if (rst) lk <= 1'b0; else lk <= #200 1'b1;
    always @(negedge cb) qb <= en_b;
    always @(negedge cr) qr <= en_r;
    assign clk_b = cb & qb;
    assign clk_r = cr & qr;
    assign locked = lk;
`else
    wire fb, c0, c1, c0n, c1n, c0u, c1u;
    MMCME2_ADV #(
        .BANDWIDTH("OPTIMIZED"), .CLKIN1_PERIOD(ACLK_NS), .DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT_F(MULT), .CLKOUT0_DIVIDE_F(DIV_R), .CLKOUT1_DIVIDE(DIV_B)
    ) u_mmcm (
        .CLKIN1(aclk), .CLKIN2(1'b0), .CLKINSEL(1'b1), .CLKFBIN(fb), .CLKFBOUT(fb), .CLKFBOUTB(),
        .CLKOUT0(c0), .CLKOUT0B(c0n), .CLKOUT1(c1), .CLKOUT1B(c1n), .CLKOUT2(), .CLKOUT2B(),
        .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .LOCKED(locked), .RST(rst), .PWRDWN(1'b0), .CLKINSTOPPED(), .CLKFBSTOPPED(),
        .DADDR(7'd0), .DCLK(1'b0), .DEN(1'b0), .DI(16'd0), .DO(), .DRDY(), .DWE(1'b0),
        .PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE());
    // inverted, never stopped: for the two registers that bring en_* over
    BUFG u_bu0 (.I(c0n), .O(c0u));
    BUFG u_bu1 (.I(c1n), .O(c1u));
    (* ASYNC_REG = "true" *) reg [1:0] s0 = 2'b00, s1 = 2'b00;
    always @(posedge c0u) s0 <= {s0[0], en_r};
    always @(posedge c1u) s1 <= {s1[0], en_b};
    BUFGCE u_bg0 (.I(c0), .CE(s0[1]), .O(clk_r));
    BUFGCE u_bg1 (.I(c1), .CE(s1[1]), .O(clk_b));
`endif
endmodule

`default_nettype wire
