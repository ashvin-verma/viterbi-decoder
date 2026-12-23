// The full build (rtl/top_hs.v) with the processing system replaced by an
// AXI4-Lite port that test_hs_top.py drives, and behavioural fast clocks
// (compile with -DSIM). The top's 50 MHz bus clock is real; cocotb only wakes
// up on it.
`timescale 1ns/1ps
`default_nettype none
module system_wrapper (
    inout wire [14:0] DDR_addr, inout wire [2:0] DDR_ba, inout wire DDR_cas_n, inout wire DDR_ck_n,
    inout wire DDR_ck_p, inout wire DDR_cke, inout wire DDR_cs_n, inout wire [3:0] DDR_dm,
    inout wire [31:0] DDR_dq, inout wire [3:0] DDR_dqs_n, inout wire [3:0] DDR_dqs_p, inout wire DDR_odt,
    inout wire DDR_ras_n, inout wire DDR_reset_n, inout wire DDR_we_n,
    inout wire FIXED_IO_ddr_vrn, inout wire FIXED_IO_ddr_vrp, inout wire [53:0] FIXED_IO_mio,
    inout wire FIXED_IO_ps_clk, inout wire FIXED_IO_ps_porb, inout wire FIXED_IO_ps_srstb,
    output wire pl_clk, output wire pl_resetn,
    output wire [31:0] M_AXI_awaddr, output wire [2:0] M_AXI_awprot, output wire M_AXI_awvalid, input wire M_AXI_awready,
    output wire [31:0] M_AXI_wdata, output wire [3:0] M_AXI_wstrb, output wire M_AXI_wvalid, input wire M_AXI_wready,
    input wire [1:0] M_AXI_bresp, input wire M_AXI_bvalid, output wire M_AXI_bready,
    output wire [31:0] M_AXI_araddr, output wire [2:0] M_AXI_arprot, output wire M_AXI_arvalid, input wire M_AXI_arready,
    input wire [31:0] M_AXI_rdata, input wire [1:0] M_AXI_rresp, input wire M_AXI_rvalid, output wire M_AXI_rready
);
    reg clk = 0, resetn = 0;
    always #10 clk = ~clk;
    reg [31:0] awaddr = 0, wdata = 0, araddr = 0;
    reg [3:0]  wstrb = 4'hF;
    reg        awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    assign pl_clk = clk;
    assign pl_resetn = resetn;
    assign M_AXI_awaddr = awaddr; assign M_AXI_awprot = 0; assign M_AXI_awvalid = awvalid;
    assign M_AXI_wdata = wdata; assign M_AXI_wstrb = wstrb; assign M_AXI_wvalid = wvalid;
    assign M_AXI_bready = bready;
    assign M_AXI_araddr = araddr; assign M_AXI_arprot = 0; assign M_AXI_arvalid = arvalid;
    assign M_AXI_rready = rready;
endmodule

module tb_hs_top;
    parameter NLANE = 1;
    wire [3:0] led;
    top_hs #(.NLANE(NLANE), .MULT(21.0), .DIV_B(3), .DIV_R(3.0), .BUILD(32'h1234ABCD)) dut (
        .led0(led[0]), .led1(led[1]), .led2(led[2]), .led3(led[3]));
endmodule
`default_nettype wire
