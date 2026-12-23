// =============================================================================
// hsv_ber.v -- full-rate bit-error-rate tester: NCORE decoder cores, each with
// its own PRBS source, encoder, puncturer, Gaussian channel and counters
// (hsv_ber_lane), and a register block in the style of
// fpga/zynq_zc7020/src/ber_tester.v.
//
// Two clocks. clk is the fast decoder clock: every core decodes one bit per
// clk (two streams of clk/2 each with ARCH 2). aclk is the bus clock of the
// register block. The two may be unrelated: commands cross as toggles through
// synchronisers, settings are only changed while stopped, and counters are
// read from a snapshot that stands still.
//
// Register map (word index = byte offset / 4):
//   0x00 CTRL     W   [0] start (reset, then run)  [1] stop  [2] snapshot
//   0x04 STATUS   R   [0] running  [1] snapshot ready (clears on CTRL[2])
//                     [15:8] NCORE  [19:16] streams per core  [31:24] L
//   0x08 MODE     RW  [2:0] rate 0..4 = 1/2 2/3 3/4 5/6 7/8
//                     [5:4] quantiser 0 = 15 levels, 1 = 8 levels, 2 = hard
//   0x0C GAIN     RW  [16:0] signal amplitude in quantiser steps, 13 fraction bits
//   0x10 SCALE    RW  [16:0] noise sigma in quantiser steps, 13 fraction bits
//   0x14 SEED     RW  bits 31 and 0 make no difference: seeds 2k and 2k+1 are the same run
//   0x18 LIMIT_LO RW  stop by itself after this many clk cycles of running
//   0x1C LIMIT_HI RW  [15:0]  (0 = run until stopped; it stops 9 cycles later,
//                     CYC tells exactly)
//   0x20 CYC_LO   R   snapshot: clk cycles run
//   0x24 CYC_HI   R
//   0x28 LANES    RW  one bit per core, all on after reset: a core that is off stays
//                     in reset (counts nothing, hardly draws power)
//   0x100 + 0x20*i, core i (snapshot):
//        +0x00/04 ERRS  decoded bit errors        +0x08/0C BITS  decoded bits compared
//        +0x10/14 RAW   channel sign errors (2 code bits per cycle)
// Eb/N0 = (GAIN/SCALE)^2 / (2 R). BER = sum ERRS / sum BITS.
// =============================================================================
`default_nettype none

module hsv_ber #(
    parameter NCORE = 2,
    parameter ARCH  = 2,
    parameter L     = 124,
    parameter AW    = 9,
    parameter COPY  = 0            // see hsv_acs.v; 0 fits more cores
) (
    input  wire        clk,         // fast
    input  wire        aclk,        // register bus
    input  wire        arst_n,
    input  wire        wr_en,
    input  wire [9:0]  wr_addr,     // word index
    input  wire [31:0] wr_data,
    input  wire [9:0]  rd_addr,
    output reg  [31:0] rd_data
);
    localparam C  = (ARCH == 2) ? 2 : 1;
    localparam NT = (NCORE + 1) / 2;          // radius tables

    // ---------------------------------------------------------------- bus side
    reg [2:0]  r_rate = 3'd0;
    reg [1:0]  r_qmode = 2'd0;
    reg [16:0] r_gain = 17'd32768, r_scale = 17'd0;
    reg [31:0] r_seed = 32'h1234_5678;
    reg [47:0] r_limit = 48'd0;
    reg [31:0] r_lanes = 32'hFFFF_FFFF;
    reg        t_start = 1'b0, t_stop = 1'b0, t_snap = 1'b0;   // toggles
    (* ASYNC_REG = "true" *) reg [2:0] a_run = 3'd0, a_sack = 3'd0;
    reg        snap_rdy = 1'b0;
    reg        f_run = 1'b0, f_rst = 1'b1, f_sack = 1'b0;      // fast side

    wire [47:0] f_cyc;
    wire [48*NCORE-1:0] f_errs, f_bits, f_raw;

    always @(posedge aclk) begin
        if (!arst_n) begin
            r_rate <= 3'd0; r_qmode <= 2'd0; r_gain <= 17'd32768; r_scale <= 17'd0;
            r_seed <= 32'h1234_5678; r_limit <= 48'd0; r_lanes <= 32'hFFFF_FFFF;
            t_start <= 1'b0; t_stop <= 1'b0; t_snap <= 1'b0; snap_rdy <= 1'b0;
            a_run <= 3'd0; a_sack <= 3'd0;
        end else begin
            a_run  <= {a_run[1:0], f_run};
            a_sack <= {a_sack[1:0], f_sack};
            if (a_sack[2] != a_sack[1]) snap_rdy <= 1'b1;
            if (wr_en) begin
                case (wr_addr)
                    10'd0: begin
                        if (wr_data[0]) t_start <= ~t_start;
                        if (wr_data[1]) t_stop  <= ~t_stop;
                        if (wr_data[2]) begin t_snap <= ~t_snap; snap_rdy <= 1'b0; end
                    end
                    10'd2: begin r_rate <= wr_data[2:0]; r_qmode <= wr_data[5:4]; end
                    10'd3: r_gain  <= wr_data[16:0];
                    10'd4: r_scale <= wr_data[16:0];
                    10'd5: r_seed  <= wr_data;
                    10'd6: r_limit[31:0]  <= wr_data;
                    10'd7: r_limit[47:32] <= wr_data[15:0];
                    10'd10: r_lanes <= wr_data;
                    default: ;
                endcase
            end
        end
    end

    // read: two clocks after rd_addr. Every lane first picks its word into a
    // register of its own, so that nothing but registers connects the lanes.
    wire [7:0] NC8 = NCORE;
    wire [3:0] C4  = C;
    wire [7:0] L8  = L;
    reg  [31:0] lane_rd [0:NCORE-1];
    reg  [31:0] core_rd, gl_rd = 32'd0;
    reg  [9:0]  ra1 = 10'd0;
    integer ci;
    always @(posedge aclk) begin
        for (ci = 0; ci < NCORE; ci = ci + 1) begin
            case (rd_addr[2:0])
                3'd0: lane_rd[ci] <= f_errs[48*ci +: 32];
                3'd1: lane_rd[ci] <= {16'd0, f_errs[48*ci + 32 +: 16]};
                3'd2: lane_rd[ci] <= f_bits[48*ci +: 32];
                3'd3: lane_rd[ci] <= {16'd0, f_bits[48*ci + 32 +: 16]};
                3'd4: lane_rd[ci] <= f_raw[48*ci +: 32];
                3'd5: lane_rd[ci] <= {16'd0, f_raw[48*ci + 32 +: 16]};
                default: lane_rd[ci] <= 32'd0;
            endcase
        end
        case (rd_addr)
            10'd1: gl_rd <= {L8, 4'd0, C4, NC8, 6'd0, snap_rdy, a_run[2]};
            10'd2: gl_rd <= {26'd0, r_qmode, 1'b0, r_rate};
            10'd3: gl_rd <= {15'd0, r_gain};
            10'd4: gl_rd <= {15'd0, r_scale};
            10'd5: gl_rd <= r_seed;
            10'd6: gl_rd <= r_limit[31:0];
            10'd7: gl_rd <= {16'd0, r_limit[47:32]};
            10'd8: gl_rd <= f_cyc[31:0];
            10'd9: gl_rd <= {16'd0, f_cyc[47:32]};
            10'd10: gl_rd <= r_lanes;
            default: gl_rd <= 32'd0;
        endcase
        ra1     <= rd_addr;
        rd_data <= core_rd;
    end
    always @* begin
        core_rd = gl_rd;
        for (ci = 0; ci < NCORE; ci = ci + 1)
            if (ra1[9:3] == 7'd8 + ci) core_rd = lane_rd[ci];
    end

    // ---------------------------------------------------------------- fast side
    (* ASYNC_REG = "true" *) reg [2:0] s_start = 3'd0, s_stop = 3'd0, s_snap = 3'd0;
    reg [6:0]  seq = 7'd0;
    reg        seq_on = 1'b0;
    reg [15:0] snap_sr = 16'd0;
    wire       p_start = s_start[2] ^ s_start[1];
    wire       p_stop  = s_stop[2]  ^ s_stop[1];
    wire       p_snap  = s_snap[2]  ^ s_snap[1];

    // cycle counter (as the lanes' counters: 8-bit sections) and limit
    reg        lim_hit = 1'b0, lim_on = 1'b0;
    wire       cy_hit;
    hsv_cnt48 u_cyc (.clk(clk), .clr(f_rst), .inc({1'b0, f_run}), .snap(snap_sr[0]), .s(f_cyc),
                     .lim(r_limit), .hit(cy_hit));

    always @(posedge clk) begin
        s_start <= {s_start[1:0], t_start};
        s_stop  <= {s_stop[1:0],  t_stop};
        s_snap  <= {s_snap[1:0],  t_snap};

        // start: 64 clocks of reset, then run
        if (p_start) begin
            seq_on <= 1'b1; seq <= 7'd0; f_rst <= 1'b1; f_run <= 1'b0;
        end else if (seq_on) begin
            seq <= seq + 7'd1;
            if (seq == 7'd63) f_rst <= 1'b0;
            if (seq == 7'd95) begin f_run <= 1'b1; seq_on <= 1'b0; end
        end else if (p_stop || lim_hit) begin
            f_run <= 1'b0;
        end

        lim_on  <= (r_limit != 48'd0);
        lim_hit <= lim_on & f_run & cy_hit;

        snap_sr <= {snap_sr[14:0], p_snap};
        if (snap_sr[15]) f_sack <= ~f_sack;      // the lanes have theirs by now
    end

    // ---------------------------------------------------------------- lanes
    wire [13*NCORE-1:0] fa;
    wire [17*2*NT-1:0]  fq;
    genvar g;
    generate
        for (g = 0; g < NT; g = g + 1) begin : g_tab
            wire [12:0] ab = (2*g + 1 < NCORE) ? fa[13*((2*g + 1 < NCORE) ? 2*g + 1 : 0) +: 13] : 13'd0;
            hsv_ftab u_ftab (.clk(clk), .aa(fa[13*2*g +: 13]), .qa(fq[17*2*g +: 17]),
                             .ab(ab), .qb(fq[17*(2*g+1) +: 17]));
        end
        for (g = 0; g < NCORE; g = g + 1) begin : g_lane
            // three registers on the way to each lane: the lanes are spread
            // over the whole device
            (* keep = "true", shreg_extract = "no" *) reg [2:0] q_rst = 3'b111, q_run = 3'b000, q_snap = 3'b000;
            always @(posedge clk) begin
                q_rst  <= {q_rst[1:0],  f_rst | ~r_lanes[g]};
                q_run  <= {q_run[1:0],  f_run};
                q_snap <= {q_snap[1:0], snap_sr[0]};
            end
            wire l_rst = q_rst[2], l_run = q_run[2], l_snap = q_snap[2];
            hsv_ber_lane #(.ARCH(ARCH), .L(L), .AW(AW), .COPY(COPY), .IDX(g)) u_lane (
                .clk(clk), .rst(l_rst), .run(l_run),
                .rate(r_rate), .qmode(r_qmode), .gain(r_gain), .scale(r_scale), .seed(r_seed),
                .f_addr(fa[13*g +: 13]), .f_data(fq[17*g +: 17]),
                .snap(l_snap),
                .s_errs(f_errs[48*g +: 48]), .s_raw(f_raw[48*g +: 48]), .s_bits(f_bits[48*g +: 48]));
        end
    endgenerate
endmodule

`default_nettype wire
