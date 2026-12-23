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

// BER tester: NCORE lanes and the register block. clk fast, aclk bus clock.
`default_nettype none
module ooc_hsv_ber #(
    parameter NCORE = 2,
    parameter ARCH  = 2
) (
    input  wire        clk,
    input  wire        aclk,
    input  wire        arst_n,
    input  wire        wr_en,
    input  wire [9:0]  wr_addr,
    input  wire [31:0] wr_data,
    input  wire [9:0]  rd_addr,
    output wire [31:0] rd_data
);
    wire gclk, gaclk;
    BUFG u_bufg  (.I(clk),  .O(gclk));
    BUFG u_bufga (.I(aclk), .O(gaclk));
    hsv_ber #(.NCORE(NCORE), .ARCH(ARCH)) u (
        .clk(gclk), .aclk(gaclk), .arst_n(arst_n), .wr_en(wr_en), .wr_addr(wr_addr),
        .wr_data(wr_data), .rd_addr(rd_addr), .rd_data(rd_data));
endmodule

// Reed-Solomon decoder alone
module ooc_rs_dec (
    input  wire       clk,
    input  wire       rst,
    input  wire       dual,
    input  wire       in_valid,
    input  wire       in_first,
    input  wire [7:0] in_byte,
    output wire       out_valid,
    output wire       out_first,
    output wire       out_last,
    output wire [7:0] out_byte,
    output wire       out_fail,
    output wire [4:0] out_nerr
);
    wire gclk;
    BUFG u_bufg (.I(clk), .O(gclk));
    rs_dec u (.clk(gclk), .rst(rst), .dual(dual), .in_valid(in_valid), .in_first(in_first), .in_byte(in_byte),
        .out_valid(out_valid), .out_first(out_first), .out_last(out_last), .out_byte(out_byte),
        .out_fail(out_fail), .out_nerr(out_nerr));
endmodule

// Whole receive chain. clk decoder clock, bclk byte clock.
module ooc_ccsds_rx #(
    parameter ARCH = 2,
    parameter RS   = 1,
    parameter RS_SHARE = 0
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        bclk,
    input  wire        brst,
    input  wire [2:0]  cfg_rate,
    input  wire        cfg_inv_c2,
    input  wire        cfg_auto,
    input  wire [12:0] cfg_thresh,
    input  wire [10:0] cfg_frame_bytes,
    input  wire [1:0]  cfg_tol,
    input  wire        cfg_derand,
    input  wire        cfg_rs,
    input  wire [3:0]  cfg_depth,
    input  wire        cfg_dual,
    output wire        in_slot,
    input  wire        in_valid,
    input  wire [3:0]  in_sym,
    input  wire        in_slip,
    output wire [1:0]  st_lock,
    output wire [1:0]  st_inv,
    output wire        ns_valid,
    output wire        ns_bad,
    output wire [12:0] ns_mis,
    output wire        ns_slip,
    output wire [1:0]  st_ovf,
    output wire [1:0]  out_valid,
    output wire [1:0]  out_first,
    output wire [1:0]  out_last,
    output wire [15:0] out_byte,
    output wire [1:0]  out_fail,
    output wire [1:0]  cw_valid,
    output wire [1:0]  cw_fail,
    output wire [9:0]  cw_nerr
);
    wire gclk, gbclk;
    BUFG u_bufg  (.I(clk),  .O(gclk));
    BUFG u_bufgb (.I(bclk), .O(gbclk));
    // settings and symbols through a register, as they would come from a
    // register block or a demodulator
    reg        r_rst = 1'b1, r_v = 1'b0, r_slip = 1'b0;
    reg [3:0]  r_sym = 4'd0;
    always @(posedge gclk) begin r_rst <= rst; r_v <= in_valid; r_sym <= in_sym; r_slip <= in_slip; end
    ccsds_rx #(.ARCH(ARCH), .RS(RS), .RS_SHARE(RS_SHARE)) u (
        .clk(gclk), .rst(r_rst), .bclk(gbclk), .brst(brst),
        .cfg_rate(cfg_rate), .cfg_inv_c2(cfg_inv_c2), .cfg_auto(cfg_auto), .cfg_thresh(cfg_thresh),
        .cfg_frame_bytes(cfg_frame_bytes), .cfg_tol(cfg_tol), .cfg_derand(cfg_derand), .cfg_rs(cfg_rs),
        .cfg_depth(cfg_depth), .cfg_dual(cfg_dual),
        .in_slot(in_slot), .in_valid(r_v), .in_sym(r_sym), .in_slip(r_slip),
        .st_lock(st_lock), .st_inv(st_inv), .ns_valid(ns_valid), .ns_bad(ns_bad), .ns_mis(ns_mis),
        .ns_slip(ns_slip), .st_ovf(st_ovf),
        .out_valid(out_valid), .out_first(out_first), .out_last(out_last), .out_byte(out_byte),
        .out_fail(out_fail), .cw_valid(cw_valid), .cw_fail(cw_fail), .cw_nerr(cw_nerr));
endmodule
`default_nettype wire
