// =============================================================================
// hsv_axil.v -- AXI4-Lite slave in front of a plain register bus
//
// Bus: wr_en with wr_addr (word index) and wr_data for one clock; a read puts
// rd_addr on the bus and takes rd_data RDLAT clocks later (the blocks behind
// it answer one to three clocks after rd_addr, a multiplexer adds one).
// One write and one read may be under way at the same time, no more: the next
// address is accepted when the answer has gone. Whole 32-bit words only: a
// write with wstrb other than 4'hF is dropped (and answered OKAY).
// =============================================================================
`default_nettype none

module hsv_axil #(
    parameter AW    = 18,          // byte address bits
    parameter RDLAT = 5
) (
    input  wire          aclk,
    input  wire          aresetn,
    input  wire [AW-1:0] s_awaddr,
    input  wire          s_awvalid,
    output wire          s_awready,
    input  wire [31:0]   s_wdata,
    input  wire [3:0]    s_wstrb,
    input  wire          s_wvalid,
    output wire          s_wready,
    output wire [1:0]    s_bresp,
    output reg           s_bvalid = 1'b0,
    input  wire          s_bready,
    input  wire [AW-1:0] s_araddr,
    input  wire          s_arvalid,
    output wire          s_arready,
    output reg  [31:0]   s_rdata = 32'd0,
    output wire [1:0]    s_rresp,
    output reg           s_rvalid = 1'b0,
    input  wire          s_rready,

    output reg           wr_en = 1'b0,
    output reg  [AW-3:0] wr_addr = {(AW-2){1'b0}},
    output reg  [31:0]   wr_data = 32'd0,
    output reg  [AW-3:0] rd_addr = {(AW-2){1'b0}},
    input  wire [31:0]   rd_data
);
    assign s_bresp = 2'b00;
    assign s_rresp = 2'b00;

    // write: address and data may come in either order
    reg          aw_v = 1'b0, w_v = 1'b0, w_full = 1'b0;
    assign s_awready = aresetn & ~aw_v & ~s_bvalid;
    assign s_wready  = aresetn & ~w_v  & ~s_bvalid;
    always @(posedge aclk) begin
        wr_en <= 1'b0;
        if (!aresetn) begin
            aw_v <= 1'b0; w_v <= 1'b0; s_bvalid <= 1'b0;
        end else begin
            if (s_awvalid & s_awready) begin aw_v <= 1'b1; wr_addr <= s_awaddr[AW-1:2]; end
            if (s_wvalid & s_wready)   begin w_v <= 1'b1; wr_data <= s_wdata; w_full <= &s_wstrb; end
            if (aw_v & w_v) begin
                wr_en <= w_full; aw_v <= 1'b0; w_v <= 1'b0; s_bvalid <= 1'b1;
            end
            if (s_bvalid & s_bready) s_bvalid <= 1'b0;
        end
    end

    // read
    reg             r_busy = 1'b0;
    reg [RDLAT-1:0] r_sr = {RDLAT{1'b0}};
    assign s_arready = aresetn & ~r_busy;
    always @(posedge aclk) begin
        if (!aresetn) begin
            r_busy <= 1'b0; r_sr <= {RDLAT{1'b0}}; s_rvalid <= 1'b0;
        end else begin
            r_sr <= {r_sr[RDLAT-2:0], s_arvalid & s_arready};
            if (s_arvalid & s_arready) begin r_busy <= 1'b1; rd_addr <= s_araddr[AW-1:2]; end
            if (r_sr[RDLAT-1]) begin s_rdata <= rd_data; s_rvalid <= 1'b1; end
            if (s_rvalid & s_rready) begin s_rvalid <= 1'b0; r_busy <= 1'b0; end
        end
    end
endmodule

`default_nettype wire
