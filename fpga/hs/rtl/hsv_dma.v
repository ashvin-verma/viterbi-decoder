// =============================================================================
// hsv_dma.v -- DMA of the receive chain (hsv_rx_unit.v): channel symbols from
// DDR into the chain, decoded frames from the chain back into DDR, through the
// processing system's S_AXI_HP0 port (AXI3, 64 bits, on the bus clock aclk).
//
// Why not the Xilinx AXI DMA: in simple mode with both directions it takes
// about 1500 LUTs and 2500 registers, plus an interconnect for its control
// port and stream converters for the two output streams. This block needs a
// fraction of that (results/post_route.md) and the device is full.
//
// Symbols in (memory -> chain)
//   One buffer, 64-bit words, little endian. Byte k holds symbol k of stream 0
//   in bits 3:0 and symbol k of stream 1 in bits 7:4, each {hard, mag[2:0]}
//   (mag 0 = erasure; hs_ccsds.quantise), the format of the old host FIFOs:
//   one byte per symbol pair, 16 symbols per word. The chain takes a symbol
//   per clk (the streams alternate), so 300 MHz needs 150 MB/s; the port does
//   400 MB/s at 50 MHz (8 bytes per beat), and reads of up to 16 beats are
//   kept in flight as long as the 511-word FIFO into clk has room for them.
//   A stream that is not used gets erasures (0). When the FIFO runs dry the
//   chain stands still (a word is always played whole, from a slot of
//   stream 0).
//
// Frames out (chain -> memory), one buffer per stream
//   A record per frame: its bytes from the start of a word on (8 to a word,
//   first byte in bits 7:0; the bytes after the frame's end in its last word
//   are zero), then one status word:
//     [15:0] bytes in the frame  [16] flagged (a codeword could not be
//     corrected)  [17] differs from the expected frame (0x1000)
//     [31:24] 0xA5  [63:32] frame number since the start of writing
//   Words are written in bursts of up to 16 that do not cross 128 bytes, as
//   soon as 16 are waiting or a frame is complete. A full buffer stops the
//   writing of that stream (flag); a frame that starts before writing is
//   started is skipped. Frames must be at least 2 bytes long.
//
// Registers (word index; byte offset 0x80 + 4 * index in hsv_rx_unit):
//   0 IN_ADDR    RW  byte address of the symbol buffer (bits 2:0 ignored)
//   1 IN_WORDS   RW  its length in 64-bit words (26 bits)
//   2 OUT0_ADDR  RW  buffer of stream 0, byte address (bits 2:0 ignored)
//   3 OUT0_WORDS RW  its size in words (26 bits)
//   4 OUT1_ADDR  RW  5 OUT1_WORDS RW  the same for stream 1
//   6 DCTRL      W   [0] start reading  [1] stop reading
//                    [2] start writing: pointers and frame numbers to 0
//                    [3] stop writing (no new frames; what waits is written)
//                R   [0] reading (requests out or data on the way)
//                    [1] writing started  [2] writing idle: nothing waits, no
//                    response outstanding  [3] read error (RRESP)  [4] write
//                    error (BRESP)  [6:5] buffer full, stream 1/0  [8:7] frame
//                    FIFO overflowed  [9] all symbols read have gone into the chain
//   7 IN_DONE    R   words read since the start of reading
//   8 OUT0_PTR   R   words written to stream 0's buffer (final when idle)
//   9 OUT1_PTR   R
//  10 OUT0_FRAMES R  frames of stream 0 since the start of writing
//  11 OUT1_FRAMES R
// Reading is started while the chain runs (or before; the FIFO waits).
// Restarting the chain (hsv_rx_unit CTRL[0]) empties the symbol FIFO but
// leaves the AXI side alone, so it never breaks a burst.
// =============================================================================
`default_nettype none

// asynchronous FIFO, block RAM, 64 bits: written on aclk, the head word
// offered on clk (hv/head, taken with pop)
module hsv_dma_fifo #(
    parameter AW = 9
) (
    input  wire          aclk,
    input  wire          a_rst,
    input  wire          we,
    input  wire [63:0]   wd,
    output reg  [AW:0]   fill = {(AW+1){1'b0}},   // aclk, one or two clocks late, never too small
    input  wire          clk,
    input  wire          f_rst,
    input  wire          pop,
    output reg           hv = 1'b0,
    output reg  [63:0]   head = 64'd0,
    output reg           empty = 1'b1             // clk: nothing in the RAM, nothing on the way to head
);
    function [AW:0] g2b(input [AW:0] gr);
        integer i;
        begin
            g2b[AW] = gr[AW];
            for (i = AW - 1; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ gr[i];
        end
    endfunction
    reg [AW:0] wbin = {(AW+1){1'b0}}, wgray = {(AW+1){1'b0}};
    reg [AW:0] rbin = {(AW+1){1'b0}}, rgray = {(AW+1){1'b0}};
    (* ASYNC_REG = "true" *) reg [AW:0] rg1 = {(AW+1){1'b0}}, rg2 = {(AW+1){1'b0}};
    (* ASYNC_REG = "true" *) reg [AW:0] wg1 = {(AW+1){1'b0}}, wg2 = {(AW+1){1'b0}};
    reg [AW:0] rbin_s = {(AW+1){1'b0}};
    wire [AW:0] wbin_n = wbin + 1'b1;
    always @(posedge aclk) begin
        rg1 <= rgray; rg2 <= rg1;
        rbin_s <= g2b(rg2);
        fill <= wbin - rbin_s;
        if (a_rst) begin
            wbin <= {(AW+1){1'b0}}; wgray <= {(AW+1){1'b0}};
        end else if (we) begin
            wbin <= wbin_n; wgray <= wbin_n ^ (wbin_n >> 1);
        end
    end
    wire [63:0] q;
    hsv_dcram #(.AW(AW), .DW(64)) u_ram (
        .wclk(aclk), .we(we & ~a_rst), .wa(wbin[AW-1:0]), .wd(wd), .rclk(clk), .ra(rbin[AW-1:0]), .rd(q));
    // clk: the RAM reads at rbin all the time; a fetch moves rbin on, and the
    // word fetched is at q two clocks later
    reg        ne = 1'b0;
    reg [1:0]  pend = 2'b00;
    wire       fetch = ~hv & ~pend[0] & ~pend[1] & ne;
    wire [AW:0] rbin_n = rbin + 1'b1;
    always @(posedge clk) begin
        wg1 <= wgray; wg2 <= wg1;
        ne    <= (rgray != wg2);
        empty <= ~ne & ~hv & ~pend[0] & ~pend[1];
        if (f_rst) begin
            rbin <= {(AW+1){1'b0}}; rgray <= {(AW+1){1'b0}}; hv <= 1'b0; pend <= 2'b00; ne <= 1'b0;
        end else begin
            pend <= {pend[0], fetch};
            if (fetch) begin rbin <= rbin_n; rgray <= rbin_n ^ (rbin_n >> 1); end
            if (pend[1]) begin head <= q; hv <= 1'b1; end
            else if (pop) hv <= 1'b0;
        end
    end
endmodule

module hsv_dma #(
    parameter IAW = 9
) (
    input  wire        aclk,
    input  wire        arst_n,          // bus reset: AXI side
    input  wire        a_rst,           // chain reset (aclk): symbol FIFO, frame state
    input  wire        wr_en,
    input  wire [3:0]  wr_addr,
    input  wire [31:0] wr_data,
    input  wire [3:0]  rd_addr,
    output reg  [31:0] rd_data,         // from registers, no clock
    // frames out of the chain (aclk), per stream; bad comes with last
    input  wire [1:0]  o_v,
    input  wire [1:0]  o_f,
    input  wire [1:0]  o_l,
    input  wire [1:0]  o_fail,
    input  wire [1:0]  o_bad,
    input  wire [15:0] o_b,
    // symbols into the chain (clk): d_v/d_s one clock after a slot of the
    // symbol's stream, as the old host FIFOs gave them
    input  wire        clk,
    input  wire        f_rst,
    input  wire        f_go,
    input  wire        slot,
    output reg         d_v = 1'b0,
    output reg  [3:0]  d_s = 4'd0,
    // AXI3 master (ID 0, INCR, 8 bytes a beat; the rest is tied off outside)
    output wire [31:0] m_araddr,
    output wire [3:0]  m_arlen,
    output reg         m_arvalid = 1'b0,
    input  wire        m_arready,
    input  wire [63:0] m_rdata,
    input  wire [1:0]  m_rresp,
    input  wire        m_rvalid,
    output wire        m_rready,
    output wire [31:0] m_awaddr,
    output wire [3:0]  m_awlen,
    output reg         m_awvalid = 1'b0,
    input  wire        m_awready,
    output wire [63:0] m_wdata,
    output wire        m_wlast,
    output reg         m_wvalid = 1'b0,
    input  wire        m_wready,
    input  wire [1:0]  m_bresp,
    input  wire        m_bvalid,
    output wire        m_bready
);
    localparam [IAW:0] ROOM = (1 << IAW) - 1 - 16 - 2;    // see rok

    // ================================================================ registers
    reg [28:0] r_iaddr = 29'd0, r_oaddr0 = 29'd0, r_oaddr1 = 29'd0;
    reg [25:0] r_iwords = 26'd0, r_ocap0 = 26'd0, r_ocap1 = 26'd0;
    wire       w_ctl = wr_en & (wr_addr == 4'd6);
    always @(posedge aclk) begin
        if (!arst_n) begin
            r_iaddr <= 29'd0; r_oaddr0 <= 29'd0; r_oaddr1 <= 29'd0;
            r_iwords <= 26'd0; r_ocap0 <= 26'd0; r_ocap1 <= 26'd0;
        end else if (wr_en) begin
            case (wr_addr)
                4'd0: r_iaddr  <= wr_data[31:3];
                4'd1: r_iwords <= wr_data[25:0];
                4'd2: r_oaddr0 <= wr_data[31:3];
                4'd3: r_ocap0  <= wr_data[25:0];
                4'd4: r_oaddr1 <= wr_data[31:3];
                4'd5: r_ocap1  <= wr_data[25:0];
                default: ;
            endcase
        end
    end

    // ================================================================ reading
    reg        rd_on = 1'b0, rerr = 1'b0, rok = 1'b0, r_start = 1'b0, r_stop = 1'b0;
    reg [1:0]  rhold = 2'b00;
    reg [28:0] ra = 29'd0;              // word address of the next request
    reg [25:0] rleft = 26'd0, rdone = 26'd0;
    reg [IAW:0] outst = {(IAW+1){1'b0}};   // words asked for, not yet here
    reg [4:0]  rlen = 5'd0;             // next request: 1..16 words, not across 128 bytes
    wire [IAW:0] fill;
    wire [4:0] to128 = 5'd16 - {1'b0, ra[3:0]};
    wire       ar_acc = m_arvalid & m_arready;
    assign m_araddr = {ra, 3'b000};
    assign m_arlen  = rlen[3:0] - 4'd1;
    assign m_rready = 1'b1;              // room was set aside before asking
    always @(posedge aclk) begin
        // rlen and rok are a clock late; rhold waits for them after every change
        rlen  <= (rleft < {21'd0, to128}) ? rleft[4:0] : to128;
        rok   <= (fill + outst) <= ROOM;
        rhold <= {rhold[0], 1'b0};
        outst <= outst + (ar_acc ? {{(IAW-4){1'b0}}, rlen} : {(IAW+1){1'b0}}) - {{IAW{1'b0}}, m_rvalid};
        if (m_rvalid) begin
            rdone <= rdone + 26'd1;
            if (m_rresp[1]) rerr <= 1'b1;
        end
        if (w_ctl & wr_data[0]) r_start <= 1'b1;
        if (w_ctl & wr_data[1]) r_stop  <= 1'b1;
        if (!arst_n) begin
            rd_on <= 1'b0; m_arvalid <= 1'b0; outst <= {(IAW+1){1'b0}}; rerr <= 1'b0; rhold <= 2'b11;
            r_start <= 1'b0; r_stop <= 1'b0;
        end else if (ar_acc) begin
            m_arvalid <= 1'b0; ra <= ra + {24'd0, rlen}; rleft <= rleft - {21'd0, rlen}; rhold <= 2'b11;
        end else if (!m_arvalid) begin
            // (a request once made stays until taken: start and stop wait for that)
            if (r_start) begin
                r_start <= 1'b0; r_stop <= 1'b0;
                rd_on <= 1'b1; ra <= r_iaddr; rleft <= r_iwords; rdone <= 26'd0; rerr <= 1'b0; rhold <= 2'b11;
            end else if (r_stop) begin
                r_stop <= 1'b0; rd_on <= 1'b0;
            end else if (rd_on & ~rhold[1] & ~rhold[0]) begin
                if (rleft == 26'd0) rd_on <= 1'b0;
                else if (rok)       m_arvalid <= 1'b1;
            end
        end
    end
    wire reading = rd_on | m_arvalid | (outst != {(IAW+1){1'b0}});

    // ---------------------------------------------------------------- into clk
    wire        hv, f_empty;
    wire [63:0] head;
    reg         go = 1'b0, lz = 1'b1;
    reg  [59:0] cur = 60'd0;
    reg  [3:0]  left = 4'd0;            // symbols left in cur
    wire        load = go & lz & hv & ~slot;    // a word starts in a slot of stream 0
    hsv_dma_fifo #(.AW(IAW)) u_fifo (
        .aclk(aclk), .a_rst(a_rst), .we(m_rvalid), .wd(m_rdata), .fill(fill),
        .clk(clk), .f_rst(f_rst), .pop(load), .hv(hv), .head(head), .empty(f_empty));
    always @(posedge clk) begin
        go  <= f_go;
        d_v <= 1'b0;
        if (f_rst) begin
            lz <= 1'b1; left <= 4'd0;
        end else if (go & ~lz) begin
            d_v <= 1'b1; d_s <= cur[3:0]; cur <= {4'd0, cur[59:4]};
            left <= left - 4'd1; lz <= (left == 4'd1);
        end else if (load) begin
            d_v <= 1'b1; d_s <= head[3:0]; cur <= head[63:4];
            left <= 4'd15; lz <= 1'b0;
        end
    end
    reg        f_drained = 1'b0;
    (* ASYNC_REG = "true" *) reg [1:0] a_drained = 2'b00;
    always @(posedge clk)  f_drained <= f_empty & lz;
    always @(posedge aclk) a_drained <= {a_drained[0], f_drained};

    // ================================================================ writing
    reg        w_on = 1'b0, w_arm = 1'b0, berr = 1'b0, wprio = 1'b0;
    reg  [1:0] o_full = 2'b00;
    reg  [5:0] rp0 = 6'd0, rp1 = 6'd0;
    reg  [25:0] optr0 = 26'd0, optr1 = 26'd0;
    wire [5:0] wp0, wp1, fm0, fm1;
    wire [1:0] o_ovf;
    wire [31:0] seq0, seq1;
    wire [63:0] mq0, mq1;
    wire        arm_go;                  // start of writing, applied while the writer is idle
    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : g_pack
            wire [5:0] rp = g ? rp1 : rp0;
            reg        act = 1'b0, wpush = 1'b0, sp1 = 1'b0, spush = 1'b0, ovf = 1'b0;
            reg  [2:0] lane = 3'd0;
            reg [63:0] w = 64'd0;
            reg [15:0] blen = 16'd0, s_len = 16'd0;
            reg        s_fail = 1'b0, s_bad = 1'b0;
            reg [31:0] seq = 32'd0;
            reg  [5:0] wp = 6'd0, fm = 6'd0;
            (* ram_style = "distributed" *) reg [63:0] mem [0:31];
            wire       take = o_v[g] & (o_f[g] ? w_on : act);
            wire [2:0] ln   = o_f[g] ? 3'd0 : lane;
            wire [7:0] by   = o_b[8*g +: 8];
            wire       full = (wp - rp) == 6'd32;
            wire       push = wpush | spush;
            always @(posedge aclk) begin
                wpush <= take & ((ln == 3'd7) | o_l[g]);
                sp1   <= take & o_l[g];
                spush <= sp1;
                if (take) begin
                    if (ln == 3'd0) w <= {56'd0, by};
                    else            w[8*ln +: 8] <= by;
                    lane <= ln + 3'd1;
                    blen <= o_f[g] ? 16'd1 : blen + 16'd1;
                    if (o_l[g]) begin
                        s_len <= o_f[g] ? 16'd1 : blen + 16'd1; s_fail <= o_fail[g]; s_bad <= o_bad[g];
                    end
                end
                if (a_rst) act <= 1'b0;
                else if (take) act <= ~o_l[g];
                if (arm_go) begin
                    wp <= 6'd0; fm <= 6'd0; seq <= 32'd0; ovf <= 1'b0; act <= 1'b0;
                end else if (push) begin
                    if (!full) begin
                        mem[wp[4:0]] <= spush ? {seq, 8'hA5, 6'd0, s_bad, s_fail, s_len} : w;
                        wp <= wp + 6'd1;
                        if (spush) fm <= wp + 6'd1;
                    end else ovf <= 1'b1;
                    if (spush) seq <= seq + 32'd1;
                end
            end
            assign o_ovf[g] = ovf;
            if (g == 0) begin : g0
                assign wp0 = wp; assign fm0 = fm; assign seq0 = seq; assign mq0 = mem[rp0[4:0]];
            end else begin : g1
                assign wp1 = wp; assign fm1 = fm; assign seq1 = seq; assign mq1 = mem[rp1[4:0]];
            end
        end
    endgenerate

    localparam [2:0] W_IDLE = 3'd0, W_CALC = 3'd1, W_LEN = 3'd2, W_AW = 3'd3, W_W = 3'd4;
    reg  [2:0] wst = W_IDLE;
    reg        ws = 1'b0;               // stream being written
    reg  [28:0] wa = 29'd0;
    reg  [5:0] wav = 6'd0;
    reg  [25:0] wroom = 26'd0;
    reg  [4:0] wlen = 5'd0, wbeats = 5'd0;
    reg  [4:0] bout = 5'd0;              // bursts without a response yet
    wire [5:0] av0 = wp0 - rp0, av1 = wp1 - rp1;
    // a burst is worth it with 16 words waiting, or when a frame's status word waits
    // (fm, just behind it, lies in rp+1 .. wp)
    wire [5:0] fd0 = fm0 - rp0, fd1 = fm1 - rp1;
    wire       el0 = (av0 >= 6'd16) | ((fd0 != 6'd0) & (fd0 <= av0));
    wire       el1 = (av1 >= 6'd16) | ((fd1 != 6'd0) & (fd1 <= av1));
    wire [4:0] wl1 = (wav < {1'b0, wto128}) ? wav[4:0] : wto128;
    wire [4:0] wl2 = (wroom < {21'd0, wl1}) ? wroom[4:0] : wl1;
    assign     arm_go = w_arm & (wst == W_IDLE);
    wire [4:0] wto128 = 5'd16 - {1'b0, wa[3:0]};
    wire       w_acc = m_wvalid & m_wready;
    assign m_awaddr = {wa, 3'b000};
    assign m_awlen  = wlen[3:0] - 4'd1;
    assign m_wdata  = ws ? mq1 : mq0;
    assign m_wlast  = (wbeats == 5'd1);
    assign m_bready = 1'b1;
    always @(posedge aclk) begin
        bout <= bout + {4'd0, (wst == W_W) & w_acc & m_wlast} - {4'd0, m_bvalid};
        if (m_bvalid & m_bresp[1]) berr <= 1'b1;
        if (w_ctl & wr_data[2]) w_arm <= 1'b1;
        if (w_ctl & wr_data[3]) w_on  <= 1'b0;
        if (!arst_n) begin
            wst <= W_IDLE; m_awvalid <= 1'b0; m_wvalid <= 1'b0; bout <= 5'd0; w_on <= 1'b0; w_arm <= 1'b0;
            berr <= 1'b0; rp0 <= 6'd0; rp1 <= 6'd0;
        end else case (wst)
            W_IDLE: begin
                if (w_arm) begin
                    // what was waiting is dropped; packers clear in this clock as well
                    w_arm <= 1'b0; w_on <= 1'b1; rp0 <= 6'd0; rp1 <= 6'd0; optr0 <= 26'd0; optr1 <= 26'd0;
                    o_full <= 2'b00; berr <= 1'b0;
                end else if ((el0 | el1) & (bout < 5'd15)) begin
                    ws  <= (el0 & el1) ? wprio : el1;
                    wst <= W_CALC;
                end
            end
            W_CALC: begin
                wa    <= ws ? (r_oaddr1 + {3'd0, optr1}) : (r_oaddr0 + {3'd0, optr0});
                wroom <= ws ? (r_ocap1 - optr1) : (r_ocap0 - optr0);
                wav   <= ws ? av1 : av0;
                wst   <= W_LEN;
                if (ws ? (optr1 >= r_ocap1) : (optr0 >= r_ocap0)) begin
                    // buffer full: what waits is dropped
                    o_full[ws] <= 1'b1;
                    if (ws) rp1 <= wp1; else rp0 <= wp0;
                    wst <= W_IDLE;
                end
            end
            W_LEN: begin
                wlen   <= wl2;
                wbeats <= wl2;
                m_awvalid <= 1'b1;
                wst <= W_AW;
            end
            W_AW: if (m_awready) begin
                m_awvalid <= 1'b0; m_wvalid <= 1'b1; wst <= W_W;
            end
            W_W: if (m_wready) begin
                if (ws) rp1 <= rp1 + 6'd1; else rp0 <= rp0 + 6'd1;
                wbeats <= wbeats - 5'd1;
                if (wbeats == 5'd1) begin
                    m_wvalid <= 1'b0;
                    if (ws) optr1 <= optr1 + {21'd0, wlen}; else optr0 <= optr0 + {21'd0, wlen};
                    wprio <= ~ws;
                    wst <= W_IDLE;
                end
            end
            default: wst <= W_IDLE;
        endcase
    end
    wire w_idle = (wst == W_IDLE) & (bout == 5'd0) & (wp0 == rp0) & (wp1 == rp1) & ~w_arm;

    // ================================================================ read back
    always @(*) begin
        case (rd_addr)
            4'd0:  rd_data = {r_iaddr, 3'b000};
            4'd1:  rd_data = {6'd0, r_iwords};
            4'd2:  rd_data = {r_oaddr0, 3'b000};
            4'd3:  rd_data = {6'd0, r_ocap0};
            4'd4:  rd_data = {r_oaddr1, 3'b000};
            4'd5:  rd_data = {6'd0, r_ocap1};
            4'd6:  rd_data = {22'd0, a_drained[1], o_ovf, o_full, berr, rerr, w_idle, w_on, reading};
            4'd7:  rd_data = {6'd0, rdone};
            4'd8:  rd_data = {6'd0, optr0};
            4'd9:  rd_data = {6'd0, optr1};
            4'd10: rd_data = seq0;
            4'd11: rd_data = seq1;
            default: rd_data = 32'd0;
        endcase
    end
endmodule

`default_nettype wire
