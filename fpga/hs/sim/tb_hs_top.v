// The full build (rtl/top_hs.v) with the processing system replaced by an
// AXI4-Lite port that test_hs_top.py drives, an AXI3 memory in place of
// S_AXI_HP0 and the DDR (hsv_axi_mem), and behavioural fast clocks (compile
// with -DSIM). The top's 50 MHz bus clock is real; cocotb only wakes up on it.
`timescale 1ns/1ps
`default_nettype none

// AXI3 slave with a memory behind it: up to 8 requests in flight each way, a
// read latency, and with stall != 0 random pauses (stall/256 of the clocks)
// on every handshake it drives. It checks the master (INCR bursts of 8-byte
// beats, at most 16, none across 4 KB, WLAST in its place, all strobes) and
// counts what is wrong in errors. Memory at address 0, 2^AW words.
module hsv_axi_mem #(
    parameter AW = 17
) (
    input  wire        clk,
    input  wire [7:0]  stall,
    input  wire [7:0]  rlat,
    output wire [31:0] errors,
    output reg  [31:0] n_ar = 32'd0,
    output reg  [31:0] n_aw = 32'd0,
    output reg  [3:0]  max_rd = 4'd0,       // most read requests in flight
    input  wire [31:0] araddr, input wire [1:0] arburst, input wire [3:0] arlen, input wire [2:0] arsize,
    input  wire        arvalid, output wire arready,
    output wire [63:0] rdata, output wire [1:0] rresp, output wire rlast, output reg rvalid = 1'b0, input wire rready,
    input  wire [31:0] awaddr, input wire [1:0] awburst, input wire [3:0] awlen, input wire [2:0] awsize,
    input  wire        awvalid, output wire awready,
    input  wire [63:0] wdata, input wire [7:0] wstrb, input wire wlast, input wire wvalid, output wire wready,
    output wire [1:0]  bresp, output reg bvalid = 1'b0, input wire bready
);
    reg [63:0] mem [0:(1<<AW)-1];
    integer i;
    initial for (i = 0; i < (1 << AW); i = i + 1) mem[i] = 64'd0;
    reg [31:0] x = 32'h2545F491, cyc = 32'd0;
    wire [31:0] x1 = x ^ (x << 13), x2 = x1 ^ (x1 >> 17), x3 = x2 ^ (x2 << 5);
    always @(posedge clk) begin x <= x3; cyc <= cyc + 1; end
    wire p_ar = x[7:0] < stall, p_r = x[15:8] < stall, p_aw = x[23:16] < stall, p_w = x[31:24] < stall;
    wire p_b = x[11:4] < stall;

    reg [31:0] er = 32'd0, ew = 32'd0;
    assign errors = er + ew;
    function bad(input [31:0] a, input [1:0] bu, input [3:0] ln, input [2:0] sz);
        bad = bu != 2'b01 || sz != 3'd3 || a[2:0] != 3'd0 || ({20'd0, a[11:0]} + 8 * ({28'd0, ln} + 1)) > 4096
              || a >= (8 << AW);
    endfunction

    // ---- reads
    reg [AW-1:0] ar_a [0:7];
    reg [3:0]    ar_l [0:7];
    reg [31:0]   ar_t [0:7];
    reg [3:0]    ar_wp = 4'd0, ar_rp = 4'd0;
    wire [3:0]   ar_n = ar_wp - ar_rp;
    assign arready = (ar_n != 4'd8) & ~p_ar;
    reg          rbusy = 1'b0;
    reg [AW-1:0] rptr = 0;
    reg [3:0]    rleft = 4'd0;
    assign rdata = mem[rptr];
    assign rlast = (rleft == 4'd0);
    assign rresp = 2'b00;
    always @(posedge clk) begin
        if (ar_n > max_rd) max_rd <= ar_n;
        if (arvalid & arready) begin
            if (bad(araddr, arburst, arlen, arsize)) begin
                er <= er + 1;
                $display("hsv_axi_mem: bad read request %h len %0d burst %0d size %0d at %0t", araddr, arlen, arburst, arsize, $time);
            end
            ar_a[ar_wp[2:0]] <= araddr[AW+2:3]; ar_l[ar_wp[2:0]] <= arlen; ar_t[ar_wp[2:0]] <= cyc;
            ar_wp <= ar_wp + 4'd1; n_ar <= n_ar + 1;
        end
        if (rvalid & rready) begin
            if (rleft == 4'd0) begin rvalid <= 1'b0; rbusy <= 1'b0; ar_rp <= ar_rp + 4'd1; end
            else begin rptr <= rptr + 1'b1; rleft <= rleft - 4'd1; rvalid <= ~p_r; end
        end else if (rbusy & ~rvalid) begin
            rvalid <= ~p_r;
        end else if (~rbusy & (ar_n != 4'd0) && (cyc - ar_t[ar_rp[2:0]] >= {24'd0, rlat})) begin
            rbusy <= 1'b1; rptr <= ar_a[ar_rp[2:0]]; rleft <= ar_l[ar_rp[2:0]];
        end
    end

    // ---- writes
    reg [AW-1:0] aw_a [0:7];
    reg [3:0]    aw_l [0:7];
    reg [3:0]    aw_wp = 4'd0, aw_rp = 4'd0, wcnt = 4'd0;
    reg [4:0]    bpend = 5'd0;
    wire [3:0]   aw_n = aw_wp - aw_rp;
    assign awready = (aw_n != 4'd8) & ~p_aw;
    assign wready  = (aw_n != 4'd0) & ~p_w;
    assign bresp   = 2'b00;
    wire         wlast_c = (wcnt == aw_l[aw_rp[2:0]]);
    always @(posedge clk) begin
        if (awvalid & awready) begin
            if (bad(awaddr, awburst, awlen, awsize)) begin
                ew <= ew + 1;
                $display("hsv_axi_mem: bad write request %h len %0d burst %0d size %0d at %0t", awaddr, awlen, awburst, awsize, $time);
            end
            aw_a[aw_wp[2:0]] <= awaddr[AW+2:3]; aw_l[aw_wp[2:0]] <= awlen;
            aw_wp <= aw_wp + 4'd1; n_aw <= n_aw + 1;
        end
        if (wvalid & wready) begin
            mem[aw_a[aw_rp[2:0]] + wcnt] <= wdata;
            if (wstrb != 8'hFF || wlast != wlast_c) begin
                ew <= ew + 1;
                $display("hsv_axi_mem: bad write beat (strobes %h, last %b, beat %0d of %0d) at %0t",
                         wstrb, wlast, wcnt, aw_l[aw_rp[2:0]], $time);
            end
            if (wlast_c) begin wcnt <= 4'd0; aw_rp <= aw_rp + 4'd1; end
            else wcnt <= wcnt + 4'd1;
        end
        bpend <= bpend + {4'd0, wvalid & wready & wlast_c} - {4'd0, bvalid & bready};
        if (bvalid & bready) bvalid <= 1'b0;
        else if (~bvalid & (bpend != 5'd0)) bvalid <= ~p_b;
    end
endmodule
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
    input wire [31:0] M_AXI_rdata, input wire [1:0] M_AXI_rresp, input wire M_AXI_rvalid, output wire M_AXI_rready,
    input wire [31:0] S_AXI_HP_araddr, input wire [1:0] S_AXI_HP_arburst, input wire [3:0] S_AXI_HP_arcache,
    input wire [5:0] S_AXI_HP_arid, input wire [3:0] S_AXI_HP_arlen, input wire [1:0] S_AXI_HP_arlock,
    input wire [2:0] S_AXI_HP_arprot, input wire [3:0] S_AXI_HP_arqos, output wire S_AXI_HP_arready,
    input wire [2:0] S_AXI_HP_arsize, input wire S_AXI_HP_arvalid,
    input wire [31:0] S_AXI_HP_awaddr, input wire [1:0] S_AXI_HP_awburst, input wire [3:0] S_AXI_HP_awcache,
    input wire [5:0] S_AXI_HP_awid, input wire [3:0] S_AXI_HP_awlen, input wire [1:0] S_AXI_HP_awlock,
    input wire [2:0] S_AXI_HP_awprot, input wire [3:0] S_AXI_HP_awqos, output wire S_AXI_HP_awready,
    input wire [2:0] S_AXI_HP_awsize, input wire S_AXI_HP_awvalid,
    output wire [5:0] S_AXI_HP_bid, input wire S_AXI_HP_bready, output wire [1:0] S_AXI_HP_bresp, output wire S_AXI_HP_bvalid,
    output wire [63:0] S_AXI_HP_rdata, output wire [5:0] S_AXI_HP_rid, output wire S_AXI_HP_rlast,
    input wire S_AXI_HP_rready, output wire [1:0] S_AXI_HP_rresp, output wire S_AXI_HP_rvalid,
    input wire [63:0] S_AXI_HP_wdata, input wire [5:0] S_AXI_HP_wid, input wire S_AXI_HP_wlast,
    output wire S_AXI_HP_wready, input wire [7:0] S_AXI_HP_wstrb, input wire S_AXI_HP_wvalid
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

    reg [7:0] hp_stall = 8'd0, hp_rlat = 8'd12;
    wire [31:0] hp_errors, hp_ar, hp_aw;
    wire [3:0]  hp_max_rd;
    assign S_AXI_HP_bid = 6'd0;
    assign S_AXI_HP_rid = 6'd0;
    hsv_axi_mem u_mem (
        .clk(clk), .stall(hp_stall), .rlat(hp_rlat), .errors(hp_errors), .n_ar(hp_ar), .n_aw(hp_aw), .max_rd(hp_max_rd),
        .araddr(S_AXI_HP_araddr), .arburst(S_AXI_HP_arburst), .arlen(S_AXI_HP_arlen), .arsize(S_AXI_HP_arsize),
        .arvalid(S_AXI_HP_arvalid), .arready(S_AXI_HP_arready),
        .rdata(S_AXI_HP_rdata), .rresp(S_AXI_HP_rresp), .rlast(S_AXI_HP_rlast), .rvalid(S_AXI_HP_rvalid), .rready(S_AXI_HP_rready),
        .awaddr(S_AXI_HP_awaddr), .awburst(S_AXI_HP_awburst), .awlen(S_AXI_HP_awlen), .awsize(S_AXI_HP_awsize),
        .awvalid(S_AXI_HP_awvalid), .awready(S_AXI_HP_awready),
        .wdata(S_AXI_HP_wdata), .wstrb(S_AXI_HP_wstrb), .wlast(S_AXI_HP_wlast), .wvalid(S_AXI_HP_wvalid), .wready(S_AXI_HP_wready),
        .bresp(S_AXI_HP_bresp), .bvalid(S_AXI_HP_bvalid), .bready(S_AXI_HP_bready));
endmodule

module tb_hs_top;
    parameter NLANE = 1;
    wire [3:0] led;
    top_hs #(.NLANE(NLANE), .MULT(21.0), .DIV_B(3), .DIV_R(3.0), .BUILD(32'h1234ABCD)) dut (
        .led0(led[0]), .led1(led[1]), .led2(led[2]), .led3(led[3]));
    // for test_hs_top.py: symbols the DMA gave the chain, and the clk_r cycles
    // from the first of them to the last (a cycle without one is a gap)
    reg        dma_clr = 1'b0;
    reg [31:0] dma_syms = 32'd0, dma_first = 32'd0, dma_last = 32'd0, rcyc = 32'd0;
    always @(posedge dut.clk_r) begin
        rcyc <= rcyc + 1;
        if (dma_clr) dma_syms <= 32'd0;
        else if (dut.u_rxu.dm_v) begin
            if (dma_syms == 32'd0) dma_first <= rcyc;
            dma_last <= rcyc;
            dma_syms <= dma_syms + 1;
        end
    end
endmodule
`default_nettype wire
