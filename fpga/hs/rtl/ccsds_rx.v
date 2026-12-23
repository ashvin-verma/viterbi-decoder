// =============================================================================
// ccsds_rx.v -- CCSDS 131.0-B receive chain around the high-speed decoder
//
//   channel symbols (4-bit soft, serial, as transmitted)
//     -> hsv_depunc     rates 1/2 .. 7/8, symbol slip
//     -> hsv_core       K=7 Viterbi decoder, one or two streams
//     -> hsv_nodesync   re-encode monitor, drives the symbol slip
//     -> ccsds_fsync    attached sync marker, either polarity, byte alignment
//     -> ccsds_derand   pseudo-randomiser
//     -> hsv_afifo      to the byte clock
//     -> ccsds_ilv      deinterleaver, depth 1..8            \
//     -> rs_dec         Reed-Solomon (255,223), 16 symbols    > cfg_rs = 1
//     -> ccsds_ilv      data bytes back into frame order     /
//     -> frame bytes
//
// The decoder side runs on clk (as fast as the decoder closes), everything
// from the FIFO on runs on bclk, which only has to be faster than the byte
// rate of one stream: clk/8 for one stream, clk/16 each for two.
//
// ARCH 2 (default) carries two independent streams: clock n of clk belongs to
// stream n mod 2. in_slot says which stream the symbol given in this clock
// belongs to. With ARCH 0 or 1 there is one stream, in_slot is 0 and
// everything of stream 1 is idle. Stream s has its own frame chain; the
// settings are common.
//
// Output per stream (bclk): the frames as {valid, first, last, byte}.
//   cfg_rs = 0: every frame_bytes bytes that follow a marker, derandomised.
//   cfg_rs = 1: frame_bytes must be 255 * cfg_depth. Out come the 223 *
//               cfg_depth data bytes of the frame in the order transmitted,
//               corrected, in one burst without gaps. out_fail (stable during
//               the burst): at least one codeword of the frame could not be
//               corrected. cw_valid/cw_fail/cw_nerr: one pulse per codeword.
// Bytes come out from the first marker found on; st_lock (clk domain) says
// whether the marker has been confirmed.
//
// Settings must be stable while rst/brst are released. rst: synchronous to
// clk, at least 16 clocks; brst: synchronous to bclk.
// =============================================================================
`default_nettype none

module ccsds_rx #(
    parameter ARCH = 2,
    parameter L    = 124,
    parameter RS   = 1,            // 0: build without Reed-Solomon decoder and interleavers
    parameter RS_SHARE = 0         // ARCH 2: 1 = both streams use one Reed-Solomon decoder
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        bclk,
    input  wire        brst,

    input  wire [2:0]  cfg_rate,        // 0: 1/2, 1: 2/3, 2: 3/4, 3: 5/6, 4: 7/8
    input  wire        cfg_inv_c2,      // C2 is sent inverted (CCSDS rate 1/2)
    input  wire        cfg_auto,        // node sync slips by itself
    input  wire [12:0] cfg_thresh,      // node sync: mismatches per 4096 code bits that mean "not in sync"
    input  wire [10:0] cfg_frame_bytes, // bytes between two markers
    input  wire [1:0]  cfg_tol,         // marker bit errors tolerated
    input  wire        cfg_derand,
    input  wire        cfg_rs,
    input  wire [3:0]  cfg_depth,       // interleaving depth 1..8
    input  wire        cfg_dual,        // Reed-Solomon symbols in the dual basis (CCSDS)

    output wire        in_slot,
    input  wire        in_valid,
    input  wire [3:0]  in_sym,          // {hard, mag[2:0]}
    input  wire        in_slip,         // manual symbol slip (pulse, in the stream's slot)

    // clk domain
    output wire [1:0]  st_lock,
    output wire [1:0]  st_inv,
    output wire        ns_valid,        // node sync monitor: one window done, stream in_slot
    output wire        ns_bad,
    output wire [12:0] ns_mis,
    output wire        ns_slip,
    output wire [1:0]  st_ovf,          // pulse: byte lost at the clock crossing (bclk too slow)

    // bclk domain
    output wire [1:0]  out_valid,
    output wire [1:0]  out_first,
    output wire [1:0]  out_last,
    output wire [15:0] out_byte,
    output wire [1:0]  out_fail,
    output wire [1:0]  cw_valid,
    output wire [1:0]  cw_fail,
    output wire [9:0]  cw_nerr
);
    localparam C = (ARCH == 2) ? 2 : 1;

    reg slot = 1'b0;
    always @(posedge clk) slot <= (C == 2) ? (rst ? 1'b0 : ~slot) : 1'b0;
    assign in_slot = slot;

    // ------------------------------------------------------------ decoder side
    wire       dp_v, dec_v, dec_b, slip_auto;
    wire [3:0] dp_s0, dp_s1;
    hsv_depunc #(.C(C)) u_depunc (
        .clk(clk), .rst(rst), .rate(cfg_rate), .inv_c2(cfg_inv_c2),
        .in_valid(in_valid), .in_sym(in_sym), .slip(in_slip | slip_auto),
        .out_valid(dp_v), .out_s0(dp_s0), .out_s1(dp_s1));
    hsv_core #(.ARCH(ARCH), .L(L)) u_core (
        .clk(clk), .rst(rst), .in_valid(dp_v), .in_s0(dp_s0), .in_s1(dp_s1),
        .out_valid(dec_v), .out_bit(dec_b));
    hsv_nodesync #(.C(C), .AW(10), .WL(12)) u_nsync (
        .clk(clk), .rst(rst), .auto(cfg_auto), .thresh(cfg_thresh),
        .in_valid(dp_v), .in_s0(dp_s0), .in_s1(dp_s1), .dec_valid(dec_v), .dec_bit(dec_b),
        .slip(slip_auto), .st_valid(ns_valid), .st_bad(ns_bad), .st_mis(ns_mis));
    assign ns_slip = slip_auto;

    // decoded bits leave in the slot their symbols came in (24 clocks later)
    reg       d_v = 1'b0, d_b = 1'b0, d_s = 1'b0;
    always @(posedge clk) begin
        d_v <= dec_v & ~rst; d_b <= dec_b; d_s <= slot;
    end

    // ------------------------------------------------------------ one Reed-Solomon decoder for two streams
    // A deinterleaver plays a block (cfg_depth codewords) when the decoder's
    // input is free. It has time for that until its other half is full: a
    // block arrives at one byte in at least 2 bclk cycles, so two blocks can
    // be played while one arrives (bclk > clk * rate / 8). The decoder keeps
    // the order; who[] remembers whose the codewords inside are.
    localparam SHARE = (RS != 0) && (RS_SHARE != 0) && (C == 2);
    wire [1:0]  dq_pend, dq_busy, dq_v, dq_f;       // from the deinterleavers
    wire [15:0] dq_b;
    wire [1:0]  dq_go = (SHARE != 0) ? {dq_pend[1] & ~dq_pend[0], 1'b1} & {2{~|dq_busy}} : 2'b11;
    wire        sh_v, sh_f, sh_l, sh_fail, sh_s;
    wire [7:0]  sh_b;
    wire [4:0]  sh_n;
    generate
        if (SHARE != 0) begin : g_shared
            reg [7:0] who = 8'd0;
            reg [2:0] wi = 3'd0, ri = 3'd0;
            wire      in_f = |(dq_v & dq_f);
            always @(posedge bclk) begin
                if (brst | ~cfg_rs) begin
                    wi <= 3'd0; ri <= 3'd0;
                end else begin
                    if (in_f) begin who[wi] <= dq_v[1]; wi <= wi + 3'd1; end
                    if (sh_v & sh_l) ri <= ri + 3'd1;
                end
            end
            assign sh_s = who[ri];
            rs_dec u_rs (
                .clk(bclk), .rst(brst | ~cfg_rs), .dual(cfg_dual),
                .in_valid(|dq_v), .in_first(in_f), .in_byte(dq_v[0] ? dq_b[7:0] : dq_b[15:8]),
                .out_valid(sh_v), .out_first(sh_f), .out_last(sh_l), .out_byte(sh_b),
                .out_fail(sh_fail), .out_nerr(sh_n));
        end else begin : g_own
            assign sh_v = 1'b0; assign sh_f = 1'b0; assign sh_l = 1'b0; assign sh_fail = 1'b0; assign sh_s = 1'b0;
            assign sh_b = 8'd0; assign sh_n = 5'd0;
        end
    endgenerate

    // ------------------------------------------------------------ per stream
    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : g_str
            if (g < C) begin : g_on
                (* keep = "true" *) reg s_rst = 1'b1;
                reg s_v = 1'b0, s_b = 1'b0;
                always @(posedge clk) begin
                    s_rst <= rst;
                    s_v   <= d_v & (d_s == g);
                    s_b   <= d_b;
                end
                wire       f_v, f_f, f_l, r_v, r_f, r_l;
                wire [7:0] f_b, r_b;
                ccsds_fsync #(.LW(11)) u_fsync (
                    .clk(clk), .rst(s_rst), .frame_bytes(cfg_frame_bytes), .tol(cfg_tol),
                    .in_valid(s_v), .in_bit(s_b),
                    .out_valid(f_v), .out_first(f_f), .out_last(f_l), .out_byte(f_b),
                    .lock(st_lock[g]), .inv(st_inv[g]), .hit(), .miss());
                ccsds_derand u_derand (
                    .clk(clk), .en(cfg_derand),
                    .in_valid(f_v), .in_first(f_f), .in_last(f_l), .in_byte(f_b),
                    .out_valid(r_v), .out_first(r_f), .out_last(r_l), .out_byte(r_b));
                wire       b_v;
                wire [9:0] b_d;
                hsv_afifo #(.DW(10), .AW(4)) u_fifo (
                    .wclk(clk), .wrst(s_rst), .wr_en(r_v), .wr_data({r_f, r_l, r_b}), .ovf(st_ovf[g]),
                    .rclk(bclk), .rrst(brst), .rd_valid(b_v), .rd_data(b_d));

                if (RS != 0) begin : g_rs
                    // deinterleave
                    wire       i_v, i_f, i_l;
                    wire [2:0] i_c;
                    wire [7:0] i_b;
                    ccsds_ilv #(.DEINT(1), .CWLEN(255)) u_deint (
                        .clk(bclk), .rst(brst | ~cfg_rs), .depth(cfg_depth),
                        .in_valid(b_v), .in_first(b_d[9]), .in_byte(b_d[7:0]),
                        .go(dq_go[g]), .pend(dq_pend[g]), .busy(dq_busy[g]),
                        .out_valid(i_v), .out_first(i_f), .out_last(i_l), .out_cw(i_c), .out_byte(i_b));
                    // decode
                    wire       c_v, c_f, c_l, c_fail;
                    wire [7:0] c_b;
                    wire [4:0] c_n;
                    assign dq_v[g] = i_v;
                    assign dq_f[g] = i_f;
                    assign dq_b[8*g +: 8] = i_b;
                    if (SHARE != 0) begin : g_sh
                        assign c_v = sh_v & (sh_s == g);
                        assign c_f = sh_f; assign c_l = sh_l; assign c_b = sh_b;
                        assign c_fail = sh_fail; assign c_n = sh_n;
                    end else begin : g_rs1
                        rs_dec u_rs (
                            .clk(bclk), .rst(brst | ~cfg_rs), .dual(cfg_dual),
                            .in_valid(i_v), .in_first(i_f), .in_byte(i_b),
                            .out_valid(c_v), .out_first(c_f), .out_last(c_l), .out_byte(c_b),
                            .out_fail(c_fail), .out_nerr(c_n));
                    end
                    // codewords leave in groups of cfg_depth, as they went in
                    reg [2:0] cwi = 3'd0;
                    reg [7:0] pos = 8'd0;
                    reg       acc_fail = 1'b0, frm_fail = 1'b0;
                    reg       q_v = 1'b0, q_f = 1'b0, cwv = 1'b0, cwf = 1'b0;
                    reg [7:0] q_b = 8'd0;
                    reg [4:0] cwn = 5'd0;
                    wire [7:0] pos_c  = c_f ? 8'd0 : pos;
                    wire       cw_end = (cwi == cfg_depth[2:0] - 3'd1);
                    always @(posedge bclk) begin
                        cwv <= 1'b0;
                        q_v <= 1'b0;
                        if (brst | ~cfg_rs) begin
                            cwi <= 3'd0; acc_fail <= 1'b0;
                        end else if (c_v) begin
                            pos <= pos_c + 8'd1;
                            q_v <= (pos_c < 8'd223);
                            q_f <= c_f & (cwi == 3'd0);
                            q_b <= c_b;
                            if (c_l) begin
                                cwv <= 1'b1; cwf <= c_fail; cwn <= c_n;
                                cwi <= cw_end ? 3'd0 : cwi + 3'd1;
                                acc_fail <= cw_end ? 1'b0 : (acc_fail | c_fail);
                                if (cw_end) frm_fail <= acc_fail | c_fail;
                            end
                        end
                    end
                    // data bytes back into the order transmitted
                    wire       o_v, o_f, o_l;
                    wire [7:0] o_b;
                    ccsds_ilv #(.DEINT(0), .CWLEN(223)) u_reint (
                        .clk(bclk), .rst(brst | ~cfg_rs), .depth(cfg_depth),
                        .in_valid(q_v), .in_first(q_f), .in_byte(q_b),
                        .go(1'b1), .pend(), .busy(),
                        .out_valid(o_v), .out_first(o_f), .out_last(o_l), .out_cw(), .out_byte(o_b));
                    reg       x_v = 1'b0, x_f = 1'b0, x_l = 1'b0, x_fail = 1'b0;
                    reg [7:0] x_b = 8'd0;
                    always @(posedge bclk) begin
                        x_v <= cfg_rs ? o_v : b_v;
                        x_f <= cfg_rs ? o_f : b_d[9];
                        x_l <= cfg_rs ? o_l : b_d[8];
                        x_b <= cfg_rs ? o_b : b_d[7:0];
                        x_fail <= cfg_rs & frm_fail;
                    end
                    assign out_valid[g] = x_v;
                    assign out_first[g] = x_f;
                    assign out_last[g]  = x_l;
                    assign out_byte[8*g +: 8] = x_b;
                    assign out_fail[g]  = x_fail;
                    assign cw_valid[g]  = cwv;
                    assign cw_fail[g]   = cwf;
                    assign cw_nerr[5*g +: 5] = cwn;
                end else begin : g_nors
                    assign dq_pend[g] = 1'b0; assign dq_busy[g] = 1'b0;
                    assign dq_v[g] = 1'b0; assign dq_f[g] = 1'b0; assign dq_b[8*g +: 8] = 8'd0;
                    assign out_valid[g] = b_v;
                    assign out_first[g] = b_d[9];
                    assign out_last[g]  = b_d[8];
                    assign out_byte[8*g +: 8] = b_d[7:0];
                    assign out_fail[g]  = 1'b0;
                    assign cw_valid[g]  = 1'b0;
                    assign cw_fail[g]   = 1'b0;
                    assign cw_nerr[5*g +: 5] = 5'd0;
                end
            end else begin : g_off
                assign dq_pend[g] = 1'b0; assign dq_busy[g] = 1'b0;
                assign dq_v[g] = 1'b0; assign dq_f[g] = 1'b0; assign dq_b[8*g +: 8] = 8'd0;
                assign st_lock[g] = 1'b0;
                assign st_inv[g]  = 1'b0;
                assign st_ovf[g]  = 1'b0;
                assign out_valid[g] = 1'b0;
                assign out_first[g] = 1'b0;
                assign out_last[g]  = 1'b0;
                assign out_byte[8*g +: 8] = 8'd0;
                assign out_fail[g]  = 1'b0;
                assign cw_valid[g]  = 1'b0;
                assign cw_fail[g]   = 1'b0;
                assign cw_nerr[5*g +: 5] = 5'd0;
            end
        end
    endgenerate
endmodule

`default_nettype wire
