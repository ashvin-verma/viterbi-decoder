// =============================================================================
// top_hs.v -- full build for the PYNQ-Z2: BER tester lanes and the CCSDS
// receive chain behind the processor's M_AXI_GP0 port.
//
// The processing system is the block design of the existing demo (50 MHz
// FCLK0, AXI4-Lite window of 256 KB at 0x43C00000; scripts/full_synth.tcl
// makes it), so the board's agent can load and drive this build as well.
//
//   0x00000  hsv_sys       identification, clocks
//   0x01000  hsv_ber       BER tester, NLANE decoder cores at clk_b
//   0x10000  hsv_rx_unit   receive chain at clk_r (64 KB)
// host/hs_board.py drives all three. Reads elsewhere give 0xDEADBEEF.
// The receive chain's DMA (hsv_dma.v) reaches DDR through S_AXI_HP0 (64 bits,
// bus clock; scripts/full_bd.tcl).
//
// LEDs: LD0 heartbeat of clk_b, LD1 receive chain running, LD2/LD3 its
// frame lock, stream 0/1.
// =============================================================================
`default_nettype none

module top_hs #(
    parameter NLANE = 8,
    parameter COPY  = 0,                 // see hsv_acs.v
    parameter real MULT  = 21.0,         // hsv_clkgen
    parameter integer DIV_B = 3,
    parameter real DIV_R = 3.0,
    parameter KHZ_B = 350000,
    parameter KHZ_R = 350000,
    parameter [31:0] BUILD = 32'd0
) (
    inout  wire [14:0] DDR_addr,
    inout  wire [2:0]  DDR_ba,
    inout  wire        DDR_cas_n,
    inout  wire        DDR_ck_n,
    inout  wire        DDR_ck_p,
    inout  wire        DDR_cke,
    inout  wire        DDR_cs_n,
    inout  wire [3:0]  DDR_dm,
    inout  wire [31:0] DDR_dq,
    inout  wire [3:0]  DDR_dqs_n,
    inout  wire [3:0]  DDR_dqs_p,
    inout  wire        DDR_odt,
    inout  wire        DDR_ras_n,
    inout  wire        DDR_reset_n,
    inout  wire        DDR_we_n,
    inout  wire        FIXED_IO_ddr_vrn,
    inout  wire        FIXED_IO_ddr_vrp,
    inout  wire [53:0] FIXED_IO_mio,
    inout  wire        FIXED_IO_ps_clk,
    inout  wire        FIXED_IO_ps_porb,
    inout  wire        FIXED_IO_ps_srstb,
    output wire        led0,
    output wire        led1,
    output wire        led2,
    output wire        led3
);
    wire        aclk, aresetn;
    wire [31:0] axi_awaddr, axi_wdata, axi_araddr, axi_rdata;
    wire [2:0]  axi_awprot, axi_arprot;
    wire [3:0]  axi_wstrb;
    wire [1:0]  axi_bresp, axi_rresp;
    wire        axi_awvalid, axi_awready, axi_wvalid, axi_wready, axi_bvalid, axi_bready;
    wire        axi_arvalid, axi_arready, axi_rvalid, axi_rready;
    wire [31:0] hp_araddr, hp_awaddr;
    wire [3:0]  hp_arlen, hp_awlen;
    wire [63:0] hp_rdata, hp_wdata;
    wire [1:0]  hp_rresp, hp_bresp;
    wire        hp_arvalid, hp_arready, hp_rvalid, hp_rready, hp_rlast;
    wire        hp_awvalid, hp_awready, hp_wvalid, hp_wready, hp_wlast, hp_bvalid, hp_bready;

    system_wrapper u_system (
        .DDR_addr(DDR_addr), .DDR_ba(DDR_ba), .DDR_cas_n(DDR_cas_n), .DDR_ck_n(DDR_ck_n),
        .DDR_ck_p(DDR_ck_p), .DDR_cke(DDR_cke), .DDR_cs_n(DDR_cs_n), .DDR_dm(DDR_dm),
        .DDR_dq(DDR_dq), .DDR_dqs_n(DDR_dqs_n), .DDR_dqs_p(DDR_dqs_p), .DDR_odt(DDR_odt),
        .DDR_ras_n(DDR_ras_n), .DDR_reset_n(DDR_reset_n), .DDR_we_n(DDR_we_n),
        .FIXED_IO_ddr_vrn(FIXED_IO_ddr_vrn), .FIXED_IO_ddr_vrp(FIXED_IO_ddr_vrp),
        .FIXED_IO_mio(FIXED_IO_mio), .FIXED_IO_ps_clk(FIXED_IO_ps_clk),
        .FIXED_IO_ps_porb(FIXED_IO_ps_porb), .FIXED_IO_ps_srstb(FIXED_IO_ps_srstb),
        .pl_clk(aclk), .pl_resetn(aresetn),
        .M_AXI_awaddr(axi_awaddr), .M_AXI_awprot(axi_awprot), .M_AXI_awvalid(axi_awvalid), .M_AXI_awready(axi_awready),
        .M_AXI_wdata(axi_wdata), .M_AXI_wstrb(axi_wstrb), .M_AXI_wvalid(axi_wvalid), .M_AXI_wready(axi_wready),
        .M_AXI_bresp(axi_bresp), .M_AXI_bvalid(axi_bvalid), .M_AXI_bready(axi_bready),
        .M_AXI_araddr(axi_araddr), .M_AXI_arprot(axi_arprot), .M_AXI_arvalid(axi_arvalid), .M_AXI_arready(axi_arready),
        .M_AXI_rdata(axi_rdata), .M_AXI_rresp(axi_rresp), .M_AXI_rvalid(axi_rvalid), .M_AXI_rready(axi_rready),
        .S_AXI_HP_araddr(hp_araddr), .S_AXI_HP_arburst(2'b01), .S_AXI_HP_arcache(4'b0011), .S_AXI_HP_arid(6'd0),
        .S_AXI_HP_arlen(hp_arlen), .S_AXI_HP_arlock(2'b00), .S_AXI_HP_arprot(3'b000), .S_AXI_HP_arqos(4'd0),
        .S_AXI_HP_arready(hp_arready), .S_AXI_HP_arsize(3'b011), .S_AXI_HP_arvalid(hp_arvalid),
        .S_AXI_HP_awaddr(hp_awaddr), .S_AXI_HP_awburst(2'b01), .S_AXI_HP_awcache(4'b0011), .S_AXI_HP_awid(6'd0),
        .S_AXI_HP_awlen(hp_awlen), .S_AXI_HP_awlock(2'b00), .S_AXI_HP_awprot(3'b000), .S_AXI_HP_awqos(4'd0),
        .S_AXI_HP_awready(hp_awready), .S_AXI_HP_awsize(3'b011), .S_AXI_HP_awvalid(hp_awvalid),
        .S_AXI_HP_bid(), .S_AXI_HP_bready(hp_bready), .S_AXI_HP_bresp(hp_bresp), .S_AXI_HP_bvalid(hp_bvalid),
        .S_AXI_HP_rdata(hp_rdata), .S_AXI_HP_rid(), .S_AXI_HP_rlast(hp_rlast), .S_AXI_HP_rready(hp_rready),
        .S_AXI_HP_rresp(hp_rresp), .S_AXI_HP_rvalid(hp_rvalid),
        .S_AXI_HP_wdata(hp_wdata), .S_AXI_HP_wid(6'd0), .S_AXI_HP_wlast(hp_wlast), .S_AXI_HP_wready(hp_wready),
        .S_AXI_HP_wstrb(8'hFF), .S_AXI_HP_wvalid(hp_wvalid));

    // ---------------------------------------------------------------- register bus
    wire        wr_en;
    wire [15:0] wr_addr, rd_addr;           // word index in the window
    wire [31:0] wr_data;
    reg  [31:0] rd_data = 32'd0;
    hsv_axil #(.AW(18), .RDLAT(5)) u_axil (
        .aclk(aclk), .aresetn(aresetn),
        .s_awaddr(axi_awaddr[17:0]), .s_awvalid(axi_awvalid), .s_awready(axi_awready),
        .s_wdata(axi_wdata), .s_wstrb(axi_wstrb), .s_wvalid(axi_wvalid), .s_wready(axi_wready),
        .s_bresp(axi_bresp), .s_bvalid(axi_bvalid), .s_bready(axi_bready),
        .s_araddr(axi_araddr[17:0]), .s_arvalid(axi_arvalid), .s_arready(axi_arready),
        .s_rdata(axi_rdata), .s_rresp(axi_rresp), .s_rvalid(axi_rvalid), .s_rready(axi_rready),
        .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data), .rd_addr(rd_addr), .rd_data(rd_data));

    wire        sel_sys = (wr_addr[15:10] == 6'd0);
    wire        sel_ber = (wr_addr[15:10] == 6'd1);
    wire        sel_rx  = (wr_addr[15:14] == 2'd1);
    wire [31:0] rd_sys, rd_ber, rd_rx;
    // rd_addr stands still during a read, so the blocks' different latencies do not matter
    always @(posedge aclk) begin
        rd_data <= (rd_addr[15:10] == 6'd0) ? rd_sys :
                   (rd_addr[15:10] == 6'd1) ? rd_ber :
                   (rd_addr[15:14] == 2'd1) ? rd_rx  : 32'hDEAD_BEEF;
    end

    // ---------------------------------------------------------------- clocks
    wire clk_b, clk_r, locked, mmcm_rst, en_b, en_r;
    hsv_clkgen #(.ACLK_NS(20.0), .MULT(MULT), .DIV_B(DIV_B), .DIV_R(DIV_R)) u_clk (
        .aclk(aclk), .rst(mmcm_rst), .locked(locked), .en_b(en_b), .en_r(en_r), .clk_b(clk_b), .clk_r(clk_r));
    hsv_sys #(.NLANE(NLANE), .KHZ_B(KHZ_B), .KHZ_R(KHZ_R), .BUILD(BUILD)) u_sys (
        .clk_b(clk_b), .clk_r(clk_r), .aclk(aclk), .arst_n(aresetn),
        .wr_en(wr_en & sel_sys), .wr_addr(wr_addr[9:0]), .wr_data(wr_data),
        .rd_addr(rd_addr[9:0]), .rd_data(rd_sys),
        .locked(locked), .mmcm_rst(mmcm_rst), .en_b(en_b), .en_r(en_r));

    // ---------------------------------------------------------------- the two blocks
    hsv_ber #(.NCORE(NLANE), .ARCH(2), .L(124), .AW(9), .COPY(COPY)) u_ber (
        .clk(clk_b), .aclk(aclk), .arst_n(aresetn),
        .wr_en(wr_en & sel_ber), .wr_addr(wr_addr[9:0]), .wr_data(wr_data),
        .rd_addr(rd_addr[9:0]), .rd_data(rd_ber));

    wire [1:0] rx_lock;
    wire       rx_run;
    hsv_rx_unit #(.L(124)) u_rxu (
        .clk(clk_r), .aclk(aclk), .arst_n(aresetn),
        .wr_en(wr_en & sel_rx), .wr_addr(wr_addr[13:0]), .wr_data(wr_data),
        .rd_addr(rd_addr[13:0]), .rd_data(rd_rx), .lock(rx_lock), .running(rx_run),
        .m_araddr(hp_araddr), .m_arlen(hp_arlen), .m_arvalid(hp_arvalid), .m_arready(hp_arready),
        .m_rdata(hp_rdata), .m_rresp(hp_rresp), .m_rvalid(hp_rvalid), .m_rready(hp_rready),
        .m_awaddr(hp_awaddr), .m_awlen(hp_awlen), .m_awvalid(hp_awvalid), .m_awready(hp_awready),
        .m_wdata(hp_wdata), .m_wlast(hp_wlast), .m_wvalid(hp_wvalid), .m_wready(hp_wready),
        .m_bresp(hp_bresp), .m_bvalid(hp_bvalid), .m_bready(hp_bready));

    // ---------------------------------------------------------------- LEDs
    reg [27:0] beat = 28'd0;
    always @(posedge clk_b) beat <= beat + 28'd1;
    assign led0 = beat[27];
    assign led1 = rx_run;
    assign led2 = rx_lock[0];
    assign led3 = rx_lock[1];
endmodule

`default_nettype wire
