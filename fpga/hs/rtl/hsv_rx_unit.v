// =============================================================================
// hsv_rx_unit.v -- the receive chain (ccsds_rx, two streams) with everything
// needed to use it from a processor: a register block, two symbol sources and
// two places where the frames go.
//
// Symbol sources (MODE[15]):
//   0  DMA from DDR (hsv_dma.v, registers at 0x80): soft symbols of any
//      origin, one byte per symbol pair, at up to a symbol per clk (both
//      streams together). The chain stands still while none are there.
//      (Until commit 019d70c this source was a FIFO per stream written
//      through the registers, 80 Msymbol/s per stream.)
//   1  a loop memory of up to 131072 channel bits, played round and round at
//      one symbol per clk through a Gaussian channel (hsv_awgn). Both
//      streams get the same bits with different noise. If the host makes the
//      loop closed (encoder state, puncture phase and marker distance carry
//      over from its end to its start; host/hs_ccsds.py does it), the chain
//      sees an endless signal at full rate.
//
// Frames out: each stream's bytes are compared with an expected frame (the
// same one for every frame) and counted, written, packed into words, to a
// ring memory of 4 KB that the host reads, and written by the DMA to a buffer
// in DDR (hsv_dma.v).
//
// Clocks: clk, the decoder clock, and aclk, the register bus, which also is
// the byte clock of the chain. A stream makes clk * rate / 16 bytes per
// second, at most 21 M at 375 MHz, and aclk has to be twice as fast as that:
// the streams share one Reed-Solomon decoder.
//
// Register map: byte offsets, 32-bit words
//   0x0000 CTRL   W   [0] start (reset, then run) [1] stop [2] snapshot of RAW, SYM
//                     [3] clear all counters [4] slip stream 0 by a symbol [5] stream 1
//   0x0004 STATUS R   [0] running [1] snapshot ready [3:2] frame lock [5:4] inverted
//                     [7:6] clock-crossing FIFO overflowed since start
//   0x0008 MODE   RW  [2:0] rate (0..4 = 1/2 2/3 3/4 5/6 7/8) [3] C2 inverted (CCSDS at 1/2)
//                     [4] automatic node sync [5] derandomise [6] Reed-Solomon [7] dual basis
//                     [9:8] marker bit errors tolerated [13:12] quantiser (hsv_ber.v)
//                     [15] source [19:16] interleaving depth 1..8 [20] ring: stop when full
//   0x000C FRAME  RW  [10:0] bytes between two markers (255*depth with Reed-Solomon)
//   0x0010 THRESH RW  [12:0] node sync threshold (hsv_sync.v)
//   0x0014 GAIN   RW  [16:0]     0x0018 SCALE RW [16:0]     0x001C SEED RW (see hsv_ber.v)
//   0x0020 LOOP   RW  [11:0] words in the loop - 1 (32 symbols a word, bit 0 first)
//   0x0040/44 RAW R   snapshot: symbols whose sign the noise flipped (source 1)
//   0x0048/4C SYM R   snapshot: symbols given to the chain
//   0x0080..0x00AC    DMA (hsv_dma.v)
//   0x0100 + 0x40*s, stream s, all 32 bits, counting on (they wrap):
//        +00 FRAMES frames out        +04 BAD    frames that differ from the expected one
//        +08 FLAG   frames flagged    +0C UNDET  frames that differ and are not flagged
//        +10 BYTES  wrong bytes       +14 CW     codewords   +18 CWFAIL  not correctable
//        +1C CORR   symbols corrected +20 SLIPS  symbol slips by the node sync
//        +24 WIN    node sync windows +28 MIS    last window's mismatches in 4096 code bits
//        +2C LOSS   frame locks lost  +30 RING   words written to the ring since start
//   0x1000..0x17FF    W   expected frame, 4 bytes a word, first byte in bits 7:0
//   0x4000..0x4FFF    R   ring of stream 0: word n of the RING count is at n mod 1024;
//                         first byte in bits 7:0; every frame starts a new word
//   0x5000..0x5FFF    R   the same words' flags: [0] first of a frame [1] last [2] frame flagged
//   0x6000..0x7FFF    R   the same for stream 1
//   0x8000..0xBFFF    W   loop memory
// Settings may only be changed while stopped.
// =============================================================================
`default_nettype none

// simple dual-port block RAM with two clocks, read data two clocks after the address
module hsv_dcram #(
    parameter AW = 12,
    parameter DW = 32
) (
    input  wire          wclk,
    input  wire          we,
    input  wire [AW-1:0] wa,
    input  wire [DW-1:0] wd,
    input  wire          rclk,
    input  wire [AW-1:0] ra,
    output reg  [DW-1:0] rd = {DW{1'b0}}
);
    (* ram_style = "block" *) reg [DW-1:0] mem [0:(1<<AW)-1];
    reg [DW-1:0] q0 = {DW{1'b0}};
    integer i;
    initial for (i = 0; i < (1 << AW); i = i + 1) mem[i] = {DW{1'b0}};
    always @(posedge wclk) if (we) mem[wa] <= wd;
    always @(posedge rclk) begin q0 <= mem[ra]; rd <= q0; end
endmodule

module hsv_rx_unit #(
    parameter L = 124,
    parameter [31:0] SALT = 32'hC2B2AE35
) (
    input  wire        clk,
    input  wire        aclk,
    input  wire        arst_n,
    input  wire        wr_en,
    input  wire [13:0] wr_addr,       // word index
    input  wire [31:0] wr_data,
    input  wire [13:0] rd_addr,
    output reg  [31:0] rd_data = 32'd0,   // three clocks after rd_addr
    output wire [1:0]  lock,          // aclk
    output wire        running,       // aclk
    // DMA, AXI3 master on aclk (hsv_dma.v)
    output wire [31:0] m_araddr,
    output wire [3:0]  m_arlen,
    output wire        m_arvalid,
    input  wire        m_arready,
    input  wire [63:0] m_rdata,
    input  wire [1:0]  m_rresp,
    input  wire        m_rvalid,
    output wire        m_rready,
    output wire [31:0] m_awaddr,
    output wire [3:0]  m_awlen,
    output wire        m_awvalid,
    input  wire        m_awready,
    output wire [63:0] m_wdata,
    output wire        m_wlast,
    output wire        m_wvalid,
    input  wire        m_wready,
    input  wire [1:0]  m_bresp,
    input  wire        m_bvalid,
    output wire        m_bready
);
    // ================================================================ settings (aclk)
    reg [20:0] r_mode   = 21'h1_00F0;     // rate 1/2, auto, derandomise, RS, dual, depth 1
    reg [10:0] r_frame  = 11'd255;
    reg [12:0] r_thresh = 13'd450;
    reg [16:0] r_gain   = 17'd32768, r_scale = 17'd0;
    reg [31:0] r_seed   = 32'h1234_5678;
    reg [11:0] r_loop   = 12'd0;
    wire [2:0] c_rate   = r_mode[2:0];
    wire       c_src    = r_mode[15];
    wire       c_oneshot = r_mode[20];

    wire       w_reg  = wr_en & (wr_addr[13:10] == 4'd0);
    wire       w_ctrl = w_reg & (wr_addr[9:0] == 10'd0);
    always @(posedge aclk) begin
        if (!arst_n) begin
            r_mode <= 21'h1_00F0; r_frame <= 11'd255; r_thresh <= 13'd450;
            r_gain <= 17'd32768; r_scale <= 17'd0; r_seed <= 32'h1234_5678; r_loop <= 12'd0;
        end else if (w_reg) begin
            case (wr_addr[9:0])
                10'd2: r_mode   <= wr_data[20:0];
                10'd3: r_frame  <= wr_data[10:0];
                10'd4: r_thresh <= wr_data[12:0];
                10'd5: r_gain   <= wr_data[16:0];
                10'd6: r_scale  <= wr_data[16:0];
                10'd7: r_seed   <= wr_data;
                10'd8: r_loop   <= wr_data[11:0];
                default: ;
            endcase
        end
    end

    // ================================================================ start and stop (aclk)
    // Both sides are held in reset together for 64 aclk cycles.
    reg        b_rst = 1'b1, b_run = 1'b0, seq_on = 1'b0, b_clr = 1'b1;
    reg [6:0]  seq = 7'd0;
    reg        t_snap = 1'b0, t_clr = 1'b0, snap_rdy = 1'b0;
    reg [1:0]  t_slip = 2'b00;
    (* ASYNC_REG = "true" *) reg [2:0] a_sack = 3'd0;
    reg        f_sack = 1'b0;
    always @(posedge aclk) begin
        a_sack <= {a_sack[1:0], f_sack};
        b_clr  <= 1'b0;
        if (!arst_n) begin
            b_rst <= 1'b1; b_run <= 1'b0; seq_on <= 1'b0; b_clr <= 1'b1; snap_rdy <= 1'b0;
        end else begin
            if (a_sack[2] != a_sack[1]) snap_rdy <= 1'b1;
            if (seq_on) begin
                seq <= seq + 7'd1;
                b_clr <= 1'b1;
                if (seq == 7'd63) b_rst <= 1'b0;
                if (seq == 7'd95) begin b_run <= 1'b1; seq_on <= 1'b0; end
            end
            if (w_ctrl) begin
                if (wr_data[0]) begin seq_on <= 1'b1; seq <= 7'd0; b_rst <= 1'b1; b_run <= 1'b0; end
                if (wr_data[1]) begin seq_on <= 1'b0; b_run <= 1'b0; end
                if (wr_data[2]) begin t_snap <= ~t_snap; snap_rdy <= 1'b0; end
                if (wr_data[3]) begin t_clr <= ~t_clr; b_clr <= 1'b1; end
                t_slip <= t_slip ^ wr_data[5:4];
            end
        end
    end
    assign running = b_run;

    // ================================================================ fast side
    (* ASYNC_REG = "true" *) reg [1:0] s_rst = 2'b11, s_run = 2'b00;
    (* ASYNC_REG = "true" *) reg [2:0] s_snap = 3'd0, s_clr = 3'd0;
    (* ASYNC_REG = "true" *) reg [2:0] s_slip0 = 3'd0, s_slip1 = 3'd0;
    (* keep = "true" *) reg f_rst = 1'b1, f_run = 1'b0, f_src = 1'b0;
    reg        clr_p = 1'b1;
    reg [7:0]  snap_sr = 8'd0;
    wire       slot;
    always @(posedge clk) begin
        s_rst  <= {s_rst[0], b_rst};
        s_run  <= {s_run[0], b_run};
        s_snap <= {s_snap[1:0], t_snap};
        s_clr  <= {s_clr[1:0], t_clr};
        s_slip0 <= {s_slip0[1:0], t_slip[0]};
        s_slip1 <= {s_slip1[1:0], t_slip[1]};
        f_rst  <= s_rst[1];
        f_run  <= s_run[1] & ~s_rst[1];
        f_src  <= c_src;
        clr_p  <= f_rst | (s_clr[2] ^ s_clr[1]);
        snap_sr <= {snap_sr[6:0], s_snap[2] ^ s_snap[1]};
        if (snap_sr[7]) f_sack <= ~f_sack;
    end

    // ---------------------------------------------------------------- loop memory
    // A bit lasts two clocks (one per stream). lsh is the word being played,
    // l_q the next one, which has been waiting at the RAM's output for long.
    reg  [11:0] la = 12'd0;
    reg         la_last = 1'b0;
    reg  [31:0] lsh = 32'd0;
    reg  [4:0]  lcnt = 5'd0;
    reg         lc0 = 1'b0, lc31 = 1'b0, ltick = 1'b0;
    wire [31:0] l_q;
    hsv_dcram #(.AW(12), .DW(32)) u_loop (
        .wclk(aclk), .we(wr_en & (wr_addr[13:12] == 2'b10)), .wa(wr_addr[11:0]), .wd(wr_data),
        .rclk(clk), .ra(la), .rd(l_q));
    always @(posedge clk) begin
        la_last <= (la == r_loop);
        lc0     <= (lcnt == 5'd0);
        lc31    <= (lcnt == 5'd31);
        if (!f_run) begin
            la <= 12'd0; lcnt <= 5'd0; ltick <= 1'b0; lsh <= l_q;
        end else begin
            ltick <= ~ltick;
            if (ltick) begin
                lcnt <= lcnt + 5'd1;
                lsh  <= lc31 ? l_q : {1'b0, lsh[31:1]};
                if (lc0) la <= la_last ? 12'd0 : la + 12'd1;
            end
        end
    end
    reg lb_v = 1'b0, lb = 1'b0;
    always @(posedge clk) begin lb_v <= f_run & f_src; lb <= lsh[0]; end
    wire       ch_v, ch_e;
    wire [3:0] ch_s;
    hsv_awgn #(.SALT(SALT)) u_chan (
        .clk(clk), .init(f_rst), .seed(r_seed), .qmode(r_mode[13:12]), .gain(r_gain), .scale(r_scale),
        .in_v(lb_v), .in_c(lb), .out_v(ch_v), .out_s(ch_s), .out_e(ch_e));

    // ---------------------------------------------------------------- DMA
    // (hsv_dma, below): a symbol in the clock after a slot of its stream
    wire       dm_v;
    wire [3:0] dm_s;
    genvar g;

    // ---------------------------------------------------------------- into the chain
    // A DMA symbol read in clock p, a slot of its stream, is at the chain's
    // input in p + 4, a slot of the same stream again.
    reg        hm_v = 1'b0, m_v = 1'b0, m_e = 1'b0, i_v = 1'b0, i_slip = 1'b0;
    reg [3:0]  hm_s = 4'd0, m_s = 4'd0, i_s = 4'd0;
    reg [1:0]  sl_pend = 2'b00, sl = 2'b00;
    always @(posedge clk) begin
        hm_v <= dm_v;
        hm_s <= dm_s;
        m_v  <= f_src ? ch_v : hm_v;
        m_s  <= f_src ? ch_s : hm_s;
        m_e  <= f_src & ch_e;
        i_v  <= m_v;
        i_s  <= m_s;
        // slips asked for by the host: a pulse in the stream's slot
        sl <= 2'b00;
        if (f_rst) sl_pend <= 2'b00;
        else begin
            if (s_slip0[2] ^ s_slip0[1]) sl_pend[0] <= 1'b1;
            else if (sl_pend[0] & ~slot) begin sl_pend[0] <= 1'b0; sl[0] <= 1'b1; end
            if (s_slip1[2] ^ s_slip1[1]) sl_pend[1] <= 1'b1;
            else if (sl_pend[1] & slot)  begin sl_pend[1] <= 1'b0; sl[1] <= 1'b1; end
        end
        i_slip <= |sl;
    end
    wire [47:0] f_raw, f_sym;
    hsv_cnt48 u_craw (.clk(clk), .clr(clr_p), .inc({1'b0, m_e}), .snap(snap_sr[0]), .s(f_raw), .lim(48'd0), .hit());
    hsv_cnt48 u_csym (.clk(clk), .clr(clr_p), .inc({1'b0, m_v}), .snap(snap_sr[0]), .s(f_sym), .lim(48'd0), .hit());

    // ================================================================ the chain
    wire [1:0]  f_lock, f_inv, f_ovf;
    wire        ns_valid, ns_bad, ns_slip;
    wire [12:0] ns_mis;
    wire [1:0]  x_v, x_f, x_l, x_fail, cw_v, cw_f;
    wire [15:0] x_b;
    wire [9:0]  cw_n;
    ccsds_rx #(.ARCH(2), .L(L), .RS(1), .RS_SHARE(1)) u_rx (
        .clk(clk), .rst(f_rst), .bclk(aclk), .brst(b_rst),
        .cfg_rate(c_rate), .cfg_inv_c2(r_mode[3]), .cfg_auto(r_mode[4]), .cfg_thresh(r_thresh),
        .cfg_frame_bytes(r_frame), .cfg_tol(r_mode[9:8]), .cfg_derand(r_mode[5]), .cfg_rs(r_mode[6]),
        .cfg_depth(r_mode[19:16]), .cfg_dual(r_mode[7]),
        .in_slot(slot), .in_valid(i_v), .in_sym(i_s), .in_slip(i_slip),
        .st_lock(f_lock), .st_inv(f_inv), .ns_valid(ns_valid), .ns_bad(ns_bad), .ns_mis(ns_mis),
        .ns_slip(ns_slip), .st_ovf(f_ovf),
        .out_valid(x_v), .out_first(x_f), .out_last(x_l), .out_byte(x_b), .out_fail(x_fail),
        .cw_valid(cw_v), .cw_fail(cw_f), .cw_nerr(cw_n));

    // events of the fast side as toggles; mis stands still until the next window
    reg [1:0]  t_win = 2'b00, t_sl = 2'b00, t_ov = 2'b00, ev_win = 2'b00, ev_sl = 2'b00, ev_ov = 2'b00;
    reg [12:0] mis_d = 13'd0;
    reg [25:0] mis_h = 26'd0;
    always @(posedge clk) begin
        ev_win <= {ns_valid & slot, ns_valid & ~slot};
        ev_sl  <= {ns_slip & slot, ns_slip & ~slot};
        ev_ov  <= f_ovf;
        mis_d  <= ns_mis;
        t_win  <= t_win ^ ev_win;
        t_sl   <= t_sl ^ ev_sl;
        t_ov   <= t_ov ^ ev_ov;
        if (ev_win[0]) mis_h[12:0]  <= mis_d;
        if (ev_win[1]) mis_h[25:13] <= mis_d;
    end

    // ================================================================ per stream, aclk
    wire [31:0] st_rd [0:1];
    wire [35:0] ring_q [0:1];
    wire [1:0]  st_lk, st_iv, st_of;
    wire [1:0]  o_v, o_f, o_l, o_fail, o_bad;      // frames at stage 3, for the DMA
    wire [15:0] o_b;
    generate
        for (g = 0; g < 2; g = g + 1) begin : g_out
            (* ASYNC_REG = "true" *) reg [1:0] lk = 2'd0, iv = 2'd0;
            (* ASYNC_REG = "true" *) reg [2:0] s_win = 3'd0, s_sl = 3'd0, s_ov = 3'd0;
            reg        lk_d = 1'b0, ovf_st = 1'b0;
            assign st_lk[g] = lk[1];
            assign st_iv[g] = iv[1];
            assign st_of[g] = ovf_st;

            // ---- compare with the expected frame (its RAM answers in two clocks)
            reg  [10:0] pos = 11'd0;
            wire [10:0] pos_c = x_f[g] ? 11'd0 : pos;
            wire [31:0] eq;
            hsv_sdpram #(.AW(9), .DW(32), .OREG(1), .STYLE("block")) u_exp (
                .clk(aclk), .we(wr_en & (wr_addr[13:9] == 5'b00010)), .wa(wr_addr[8:0]), .wd(wr_data),
                .ra(pos_c[10:2]), .rd(eq));
            reg [1:0]  p1 = 2'd0, p2 = 2'd0;
            reg [7:0]  b1 = 8'd0, b2 = 8'd0, b3 = 8'd0;
            reg [3:0]  f1 = 4'd0, f2 = 4'd0, f3 = 4'd0;    // {valid, first, last, fail}
            reg        ne3 = 1'b0, acc = 1'b0;
            wire       bad3 = ne3 | (acc & ~f3[2]);
            assign o_v[g] = f3[3]; assign o_f[g] = f3[2]; assign o_l[g] = f3[1]; assign o_fail[g] = f3[0];
            assign o_bad[g] = bad3; assign o_b[8*g +: 8] = b3;
            // ---- counters
            reg [31:0] n_fr = 0, n_bad = 0, n_flag = 0, n_und = 0, n_by = 0, n_cw = 0, n_cf = 0, n_co = 0;
            reg [31:0] n_sl = 0, n_win = 0, n_loss = 0;
            reg [12:0] mis = 13'd0;
            always @(posedge aclk) begin
                lk <= {lk[0], f_lock[g]}; iv <= {iv[0], f_inv[g]}; lk_d <= lk[1];
                s_win <= {s_win[1:0], t_win[g]};
                s_sl  <= {s_sl[1:0], t_sl[g]};
                s_ov  <= {s_ov[1:0], t_ov[g]};
                if (x_v[g]) pos <= pos_c + 11'd1;
                p1 <= pos_c[1:0]; b1 <= x_b[8*g +: 8]; f1 <= {x_v[g] & ~b_rst, x_f[g], x_l[g], x_fail[g]};
                p2 <= p1; b2 <= b1; f2 <= f1;
                ne3 <= (eq[8*p2 +: 8] != b2); f3 <= f2; b3 <= b2;
                if (f3[3]) acc <= bad3;
                if (s_win[2] != s_win[1]) mis <= mis_h[13*g +: 13];
                if (b_rst) ovf_st <= 1'b0;
                else if (s_ov[2] != s_ov[1]) ovf_st <= 1'b1;
                if (b_clr) begin
                    n_fr <= 0; n_bad <= 0; n_flag <= 0; n_und <= 0; n_by <= 0; n_cw <= 0; n_cf <= 0; n_co <= 0;
                    n_sl <= 0; n_win <= 0; n_loss <= 0;
                end else begin
                    if (f3[3] & ne3) n_by <= n_by + 1;
                    if (f3[3] & f3[1]) begin
                        n_fr <= n_fr + 1;
                        if (bad3)          n_bad  <= n_bad + 1;
                        if (f3[0])         n_flag <= n_flag + 1;
                        if (bad3 & ~f3[0]) n_und  <= n_und + 1;
                    end
                    if (cw_v[g]) begin
                        n_cw <= n_cw + 1;
                        n_co <= n_co + cw_n[5*g +: 5];
                        if (cw_f[g]) n_cf <= n_cf + 1;
                    end
                    if (s_win[2] != s_win[1]) n_win <= n_win + 1;
                    if (s_sl[2] != s_sl[1])   n_sl  <= n_sl + 1;
                    if (lk_d & ~lk[1])        n_loss <= n_loss + 1;
                end
            end

            // ---- ring
            reg [31:0] cw = 32'd0, capw = 32'd0;
            reg [2:0]  cfl = 3'd0;
            reg [1:0]  nb = 2'd0;
            reg        act = 1'b0, ff = 1'b0, cwe = 1'b0;
            wire [1:0] lane = x_f[g] ? 2'd0 : nb;
            wire       cok  = x_v[g] & (x_f[g] | act) & ~(c_oneshot & (|capw[31:10]));
            always @(posedge aclk) begin
                cwe <= 1'b0;
                if (cwe) capw <= capw + 1;
                if (b_rst) begin
                    capw <= 32'd0; act <= 1'b0; ff <= 1'b0;
                end else if (cok) begin
                    act <= ~x_l[g];
                    cw[8*lane +: 8] <= x_b[8*g +: 8];
                    nb  <= lane + 2'd1;
                    if (x_f[g]) ff <= 1'b1;
                    if (lane == 2'd3 || x_l[g]) begin
                        cwe <= 1'b1; cfl <= {x_fail[g], x_l[g], x_f[g] | ff}; ff <= 1'b0;
                    end
                end
            end
            hsv_sdpram #(.AW(10), .DW(36), .OREG(1), .STYLE("block")) u_ring (
                .clk(aclk), .we(cwe & ~(c_oneshot & (|capw[31:10]))), .wa(capw[9:0]), .wd({1'b0, cfl, cw}),
                .ra(rd_addr[9:0]), .rd(ring_q[g]));

            reg [31:0] rq = 32'd0;
            always @(posedge aclk) begin
                case (rd_addr[3:0])
                    4'd0:  rq <= n_fr;
                    4'd1:  rq <= n_bad;
                    4'd2:  rq <= n_flag;
                    4'd3:  rq <= n_und;
                    4'd4:  rq <= n_by;
                    4'd5:  rq <= n_cw;
                    4'd6:  rq <= n_cf;
                    4'd7:  rq <= n_co;
                    4'd8:  rq <= n_sl;
                    4'd9:  rq <= n_win;
                    4'd10: rq <= {19'd0, mis};
                    4'd11: rq <= n_loss;
                    4'd12: rq <= capw;
                    default: rq <= 32'd0;
                endcase
            end
            assign st_rd[g] = rq;
        end
    endgenerate
    assign lock = st_lk;

    // ================================================================ DMA
    wire [31:0] dma_rd;
    hsv_dma u_dma (
        .aclk(aclk), .arst_n(arst_n), .a_rst(b_rst),
        .wr_en(w_reg & (wr_addr[9:4] == 6'd2)), .wr_addr(wr_addr[3:0]), .wr_data(wr_data),
        .rd_addr(rd_addr[3:0]), .rd_data(dma_rd),
        .o_v(o_v), .o_f(o_f), .o_l(o_l), .o_fail(o_fail), .o_bad(o_bad), .o_b(o_b),
        .clk(clk), .f_rst(f_rst), .f_go(f_run & ~f_src), .slot(slot), .d_v(dm_v), .d_s(dm_s),
        .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rvalid(m_rvalid), .m_rready(m_rready),
        .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awvalid(m_awvalid), .m_awready(m_awready),
        .m_wdata(m_wdata), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
        .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready));

    // ================================================================ read multiplexer
    reg [31:0] gl = 32'd0, r2 = 32'd0;
    reg [13:0] a1 = 14'd0, a2 = 14'd0;
    always @(posedge aclk) begin
        case (rd_addr[9:0])
            10'd1:   gl <= {24'd0, st_of, st_iv, st_lk, snap_rdy, b_run};
            10'd2:   gl <= {11'd0, r_mode};
            10'd3:   gl <= {21'd0, r_frame};
            10'd4:   gl <= {19'd0, r_thresh};
            10'd5:   gl <= {15'd0, r_gain};
            10'd6:   gl <= {15'd0, r_scale};
            10'd7:   gl <= r_seed;
            10'd8:   gl <= {20'd0, r_loop};
            10'd16:  gl <= f_raw[31:0];
            10'd17:  gl <= {16'd0, f_raw[47:32]};
            10'd18:  gl <= f_sym[31:0];
            10'd19:  gl <= {16'd0, f_sym[47:32]};
            default: gl <= (rd_addr[9:4] == 6'd2) ? dma_rd : 32'd0;
        endcase
        a1 <= rd_addr; a2 <= a1;
        r2 <= (a1[9:5] == 5'b00010) ? st_rd[a1[4]] : gl;       // 0x100..0x17F
        rd_data <= !a2[12] ? r2 : (a2[10] ? {29'd0, ring_q[a2[11]][34:32]} : ring_q[a2[11]][31:0]);
    end
endmodule

`default_nettype wire
