// =============================================================================
// hsv_sys.v -- identification and clocks of the full build
//
//   0x00 MAGIC   R   'HSV1'
//   0x04 STATUS  R   [0] MMCM locked [1] fast clocks on [15:8] BER lanes
//                    [19:16] receive streams
//   0x08 KHZ_B   R   clock of the BER lanes the build is timed for, kHz
//   0x0C CNT_B   R   the same measured: edges of clk/64 in 2^20 aclk cycles,
//                    f(clk) = CNT * 32 / 2^20 * f(aclk)
//   0x10 KHZ_R   R   clock of the receive chain, kHz      0x14 CNT_R  measured
//   0x18 BUILD   R   first 32 bits of the git commit
//   0x1C CTRL    RW  [0] W: reset the MMCM  [1] stop the clock of the BER lanes
//                    [2] stop the clock of the receive chain (both are on after
//                    reset; a stopped clock saves its power, the block keeps its
//                    state)  [31:16] R: times the MMCM lost lock
//
// The MMCM is reset by itself as long as it is not locked (every 2^17 aclk
// cycles): on PYNQ Linux the bitstream is loaded while the bus clock still
// has another frequency, and a clock that changes under an MMCM can leave it
// stuck until it is reset. The fast clocks are let through only once the MMCM
// has been locked for a while: block RAMs (the noise tables) must not see
// what comes out before.
// =============================================================================
`default_nettype none

module hsv_sys #(
    parameter NLANE = 8,
    parameter KHZ_B = 350000,
    parameter KHZ_R = 350000,
    parameter [31:0] BUILD = 32'd0
) (
    input  wire        clk_b,
    input  wire        clk_r,
    input  wire        aclk,
    input  wire        arst_n,
    input  wire        wr_en,
    input  wire [9:0]  wr_addr,
    input  wire [31:0] wr_data,
    input  wire [9:0]  rd_addr,
    output reg  [31:0] rd_data = 32'd0,     // one clock after rd_addr
    input  wire        locked,              // from the MMCM, asynchronous
    output reg         mmcm_rst = 1'b1,
    output reg         en_b = 1'b0,         // fast clocks let through
    output reg         en_r = 1'b0
);
    (* ASYNC_REG = "true" *) reg [2:0] lk = 3'd0;
    reg [16:0] wdog = 17'd0;
    reg [15:0] nloss = 16'd0;
    reg [5:0]  settle = 6'd0;
    reg        ok = 1'b0;
    reg [1:0]  halt = 2'b00;
    always @(posedge aclk) begin
        lk <= {lk[1:0], locked};
        en_b <= ok & ~halt[0];
        en_r <= ok & ~halt[1];
        if (!arst_n) begin
            wdog <= 17'd0; mmcm_rst <= 1'b1; ok <= 1'b0; settle <= 6'd0; nloss <= 16'd0; halt <= 2'b00;
        end else begin
            if (wr_en && wr_addr == 10'd7) halt <= wr_data[2:1];
            if (wr_en && wr_addr == 10'd7 && wr_data[0]) begin
                mmcm_rst <= 1'b1; wdog <= 17'd0;
            end else if (lk[2]) begin
                wdog <= 17'd0; mmcm_rst <= 1'b0;
            end else begin
                wdog <= wdog + 17'd1;
                mmcm_rst <= (wdog[16:5] == 12'd0);         // 32 cycles of reset, then wait
            end
            if (!lk[2] || mmcm_rst) begin
                settle <= 6'd0; ok <= 1'b0;
                if (ok) nloss <= nloss + 16'd1;
            end else if (!(&settle)) settle <= settle + 6'd1;
            else ok <= 1'b1;
        end
    end

    // frequency counters
    reg  [19:0] win = 20'd0;
    always @(posedge aclk) win <= win + 20'd1;
    wire [1:0]  fclk = {clk_r, clk_b};
    wire [23:0] meas [0:1];
    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : g_f
            reg [5:0] fdiv = 6'd0;
            always @(posedge fclk[g]) fdiv <= fdiv + 6'd1;
            (* ASYNC_REG = "true" *) reg [2:0] fs = 3'd0;
            reg [23:0] cnt = 24'd0, m = 24'd0;
            always @(posedge aclk) begin
                fs <= {fs[1:0], fdiv[5]};
                if (&win) begin m <= cnt + (fs[2] ^ fs[1]); cnt <= 24'd0; end
                else      cnt <= cnt + (fs[2] ^ fs[1]);
            end
            assign meas[g] = m;
        end
    endgenerate

    wire [31:0] KB32 = KHZ_B, KR32 = KHZ_R;
    wire [7:0]  NL8  = NLANE;
    always @(posedge aclk) begin
        case (rd_addr)
            10'd0: rd_data <= 32'h4853_5631;
            10'd1: rd_data <= {12'd0, 4'd2, NL8, 6'd0, ok, lk[2]};
            10'd2: rd_data <= KB32;
            10'd3: rd_data <= {8'd0, meas[0]};
            10'd4: rd_data <= KR32;
            10'd5: rd_data <= {8'd0, meas[1]};
            10'd6: rd_data <= BUILD;
            10'd7: rd_data <= {nloss, 13'd0, halt, 1'b0};
            default: rd_data <= 32'd0;
        endcase
    end
endmodule

`default_nettype wire
