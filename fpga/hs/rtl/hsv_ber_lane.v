// =============================================================================
// hsv_ber_lane.v -- one decoder core with its full-rate test channel
//
//   PRBS-31 -> K=7 encoder -> puncture -> BPSK + Gaussian noise -> quantiser
//           -> hsv_core -> compare with the delayed PRBS -> error counters
//
// A new information bit every clock. With ARCH 2 the core carries two
// streams, so even clocks are one stream and odd clocks the other: each
// stream has its own encoder state and puncture phase (C-slow registers) and
// takes every other bit of the PRBS.
//
// Channel: code bit 0 is sent as +gain, 1 as -gain, the noise sample (unit
// variance, hsv_gauss) is multiplied by scale and added; that is one DSP48
// per code bit. gain and scale are in quantiser steps, unsigned with 13
// fraction bits: amplitude A and noise sigma give gain = A/step,
// scale = sigma/step, and Es/N0 = (gain/scale)^2 / 2.
//   qmode 0: 15 levels, round to nearest, clamp +-7   -> {hard, mag}
//   qmode 1:  8 levels (3-bit), floor, clamp -4..3    -> mag 1, 3, 5, 7
//   qmode 2: hard decision                            -> mag 7
// A punctured code bit is given to the decoder as mag 0. rate: 0 = 1/2,
// 1 = 2/3, 2 = 3/4, 3 = 5/6, 4 = 7/8 (CCSDS 131.0-B table 3-1, as
// src/ccsds_tx.v). The CCSDS inversion of C2 is not applied: with this noise
// it changes nothing.
//
// rst (synchronous, >= 32 clocks) loads the seeds and clears everything; run
// lets bits flow. Counting stops when run falls; a new measurement starts
// with rst. Counters are 48 bits in six 8-bit sections with registered
// carries, and snap copies them (section by section, so the copy is
// consistent) to the s_* outputs, which then stand still (6 clocks later).
//
//   s_errs  decoded bits that differ from the source
//   s_raw   code bits whose sign the noise flipped (punctured ones included),
//           two per clock: the measured raw error rate must be Q(gain/scale)
//           (qmode 0: the mean of Q((gain +- 0.5)/scale), its sign changes at -0.5)
//   s_bits  decoded bits compared
// =============================================================================
`default_nettype none

module hsv_cnt48 (
    input  wire        clk,
    input  wire        clr,
    input  wire [1:0]  inc,
    input  wire        snap,
    output reg  [47:0] s = 48'd0,
    input  wire [47:0] lim,        // hit: the count was lim seven clocks ago
    output reg         hit = 1'b0
);
    reg [8:0] q [0:5];             // {carry, 8 bits}
    reg [5:0] sn = 6'd0;
    reg [5:0] eq = 6'd0;
    reg [4:0] dl [0:5];            // section k is k clocks behind: delay its flag 5-k
    integer k;
    initial for (k = 0; k < 6; k = k + 1) begin q[k] = 9'd0; dl[k] = 5'd0; end
    always @(posedge clk) begin
        for (k = 0; k < 6; k = k + 1) begin
            if (clr) q[k] <= 9'd0;
            else     q[k] <= {1'b0, q[k][7:0]} + ((k == 0) ? {7'd0, inc} : {8'd0, q[(k == 0) ? 0 : k - 1][8]});
            if (sn[k]) s[8*k +: 8] <= q[k][7:0];
            eq[k] <= (q[k][7:0] == lim[8*k +: 8]);
            dl[k] <= {dl[k][3:0], eq[k]};
        end
        sn  <= {sn[4:0], snap};
        hit <= eq[5] & dl[4][0] & dl[3][1] & dl[2][2] & dl[1][3] & dl[0][4];
    end
endmodule

module hsv_ber_lane #(
    parameter ARCH = 2,
    parameter L    = 124,
    parameter AW   = 9,
    parameter COPY = 1,
    parameter IDX  = 0             // lane number: different seeds
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        run,
    input  wire [2:0]  rate,
    input  wire [1:0]  qmode,
    input  wire [16:0] gain,
    input  wire [16:0] scale,
    input  wire [31:0] seed,
    output wire [12:0] f_addr,     // radius table (hsv_ftab), shared by two lanes
    input  wire [16:0] f_data,
    input  wire        snap,
    output wire [47:0] s_errs,
    output wire [47:0] s_raw,
    output wire [47:0] s_bits
);
    localparam C = (ARCH == 2) ? 2 : 1;
    // clocks from a source bit to its decoded bit at the comparator
    localparam LATC = C * (4 * L - 1) + 29;
    localparam [31:0] SALT = 32'h9E3779B9 * (IDX + 1);

    (* keep = "true" *) reg rst_r = 1'b1, rst_c = 1'b1;
    (* keep = "true" *) reg [5:0] rst_g = 6'h3F;           // noise generators
    (* keep = "true" *) reg run_r = 1'b0, run_p = 1'b0;    // run_p: the PRBS
    always @(posedge clk) begin
        rst_r <= rst; rst_c <= rst; rst_g <= {6{rst}};
        run_r <= run & ~rst; run_p <= run & ~rst;
    end

    // ---------------------------------------------------------------- source and encoder
    reg  [30:0] prbs = 31'd1;
    wire        sb   = prbs[30] ^ prbs[27];
    wire [30:0] pseed = (seed[30:0] ^ SALT[30:0]) | 31'd1;
    wire [5:0]  est;
    wire [2:0]  pph;
    wire [6:0]  ereg = {est, sb};
    // {last phase, keep C1, keep C2} of the puncture pattern
    function [4:0] punc;
        input [2:0] r;
        input [2:0] ph;
        reg [2:0] last;
        reg [1:0] keep;
        begin
            keep = 2'b11; last = 3'd0;
            case (r)
                3'd1: begin last = 3'd1; keep = (ph == 3'd0) ? 2'b11 : 2'b01; end
                3'd2: begin last = 3'd2;
                    case (ph) 3'd0: keep = 2'b11; 3'd1: keep = 2'b01; default: keep = 2'b10; endcase end
                3'd3: begin last = 3'd4;
                    case (ph) 3'd0: keep = 2'b11; 3'd1, 3'd3: keep = 2'b01; default: keep = 2'b10; endcase end
                3'd4: begin last = 3'd6;
                    case (ph) 3'd0: keep = 2'b11; 3'd4, 3'd6: keep = 2'b10; default: keep = 2'b01; endcase end
                default: ;
            endcase
            punc = {last, keep};
        end
    endfunction
    wire [2:0] plast;
    wire [1:0] pkeep;              // {C1, C2} transmitted
    assign {plast, pkeep} = punc(rate, pph);
    hsv_creg #(.C(C), .W(6)) u_est (.clk(clk), .rst(rst_r), .en(run_r), .d(ereg[5:0]), .q(est));
    hsv_creg #(.C(C), .W(3)) u_pph (.clk(clk), .rst(rst_r), .en(run_r),
                                    .d((pph == plast) ? 3'd0 : pph + 3'd1), .q(pph));

    // data path: v = valid, c = code bits, k = keep
    reg       d1_v = 1'b0, d1_c0 = 1'b0, d1_c1 = 1'b0;
    reg [1:0] d1_k = 2'b00;
    always @(posedge clk) begin
        if (rst_r)      prbs <= pseed;
        else if (run_p) prbs <= {prbs[29:0], sb};
        d1_v  <= run_r;
        d1_c0 <= ^(ereg & 7'o117);
        d1_c1 <= ^(ereg & 7'o155);
        d1_k  <= pkeep;
    end

    // ---------------------------------------------------------------- noise and channel
    wire signed [24:0] n0, n1;
    hsv_gauss #(.SALT(SALT)) u_gauss (.clk(clk), .init(rst_g), .seed(seed),
                                      .f_addr(f_addr), .f_data(f_data), .n0(n0), .n1(n1));

    // +-gain with 33 fraction bits, plus one half for rounding (qmode 0)
    reg signed [47:0] c_pos = 48'sd0, c_neg = 48'sd0;
    reg signed [17:0] sc = 18'sd0;
    reg [1:0]         qm = 2'd0;
    wire signed [47:0] g48 = $signed({11'd0, gain, 20'd0});
    wire signed [47:0] rnd = (qmode == 2'd0) ? 48'sd4294967296 : 48'sd0;
    always @(posedge clk) begin
        c_pos <= rnd + g48;
        c_neg <= rnd - g48;
        sc    <= $signed({1'b0, scale});
        qm    <= qmode;
    end

    (* use_dsp = "yes" *) reg signed [24:0] na0 = 25'sd0, na1 = 25'sd0;
    (* use_dsp = "yes" *) reg signed [17:0] sb0 = 18'sd0, sb1 = 18'sd0;
    (* use_dsp = "yes" *) reg signed [42:0] m0 = 43'sd0, m1 = 43'sd0;
    (* use_dsp = "yes" *) reg signed [47:0] cc0 = 48'sd0, cc1 = 48'sd0, p0 = 48'sd0, p1 = 48'sd0;
    reg signed [47:0] cs0 = 48'sd0, cs1 = 48'sd0;
    reg [4:0] d2 = 5'd0, d3 = 5'd0, d4 = 5'd0, d5 = 5'd0, d6 = 5'd0;   // {v, c0, c1, k}
    always @(posedge clk) begin
        na0 <= n0; na1 <= n1; sb0 <= sc; sb1 <= sc;
        m0  <= na0 * sb0;
        m1  <= na1 * sb1;
        cs0 <= d1_c0 ? c_neg : c_pos;                 // d2
        cs1 <= d1_c1 ? c_neg : c_pos;
        cc0 <= cs0; cc1 <= cs1;                       // d3
        p0  <= m0 + cc0;                              // d4
        p1  <= m1 + cc1;
        d2 <= {d1_v, d1_c0, d1_c1, d1_k};
        d3 <= d2; d4 <= d3; d5 <= d4; d6 <= d5;
    end

    // ---------------------------------------------------------------- quantiser (three clocks)
    // integer part of p: 10 bits are enough (|p| < 2^8 steps)
    function [5:0] qa;             // {sign, in range, low 3 bits... } stage 1
        input [9:0] q;
        input [1:0] mode;
        reg neg, inr;
        begin
            neg = q[9];
            if (mode == 2'd0) inr = neg ? (&q[8:3] && q[2:0] != 3'd0) : ~|q[8:3];
            else              inr = neg ? (&q[8:2]) : ~|q[8:2];
            qa = {neg, inr, mode[1], q[2:0]};
        end
    endfunction
    function [3:0] qb;             // {hard, mag} stage 2
        input [5:0] a;
        input       mode0;         // 1: 8 levels
        reg [2:0] mag;
        begin
            if (a[3])            mag = 3'd7;                                   // hard decision
            else if (!a[4])      mag = 3'd7;                                   // clamp
            else if (!mode0)     mag = a[5] ? (3'd0 - a[2:0]) : a[2:0];        // |q|
            else                 mag = a[5] ? {~a[1:0], 1'b1} : {a[1:0], 1'b1};
            qb = {a[5], mag};
        end
    endfunction
    reg [5:0] q0a = 6'd0, q1a = 6'd0;
    reg [3:0] s0 = 4'd0, s1 = 4'd0;
    reg       sv = 1'b0;
    reg [1:0] raw = 2'd0;
    // a fabric register behind each DSP: the quantiser need not sit at the
    // DSP column
    (* dont_touch = "true" *) reg [9:0] pq0 = 10'd0, pq1 = 10'd0;
    always @(posedge clk) begin
        pq0 <= p0[42:33];                             // d5
        pq1 <= p1[42:33];
        q0a <= qa(pq0, qm);                           // d6
        q1a <= qa(pq1, qm);
        s0  <= d6[1] ? qb(q0a, qm[0]) : {q0a[5], 3'd0};   // d7: punctured -> erasure
        s1  <= d6[0] ? qb(q1a, qm[0]) : {q1a[5], 3'd0};
        sv  <= d6[4];
        raw <= d6[4] ? ({1'b0, q0a[5] ^ d6[3]} + {1'b0, q1a[5] ^ d6[2]}) : 2'd0;
    end

    // ---------------------------------------------------------------- decoder
    wire dv, db;
    hsv_core #(.ARCH(ARCH), .L(L), .AW(AW), .COPY(COPY)) u_core (
        .clk(clk), .rst(rst_c), .in_valid(sv), .in_s0(s0), .in_s1(s1),
        .out_valid(dv), .out_bit(db));

    // ---------------------------------------------------------------- reference and counters
    // the reference PRBS starts LATC clocks after the source
    reg [11:0] lat = 12'd0;
    reg        ref_go = 1'b0;
    reg [30:0] rprbs = 31'd1;
    wire       rb = rprbs[30] ^ rprbs[27];
    reg        e_v = 1'b0, e_x = 1'b0;
    always @(posedge clk) begin
        if (rst_r) begin
            lat <= 12'd0; ref_go <= 1'b0; rprbs <= pseed;
        end else begin
            if (run_r && !ref_go) begin
                lat <= lat + 12'd1;
                if (lat == LATC - 1) ref_go <= 1'b1;
            end
            if (ref_go) rprbs <= {rprbs[29:0], rb};
        end
        e_v <= dv & run_r & ~rst_r;
        e_x <= dv & run_r & ~rst_r & (db ^ rb);
    end
    hsv_cnt48 u_cerr (.clk(clk), .clr(rst_r), .inc({1'b0, e_x}), .snap(snap), .s(s_errs), .lim(48'd0), .hit());
    hsv_cnt48 u_cbit (.clk(clk), .clr(rst_r), .inc({1'b0, e_v}), .snap(snap), .s(s_bits), .lim(48'd0), .hit());
    hsv_cnt48 u_craw (.clk(clk), .clr(rst_r), .inc(run_r ? raw : 2'd0), .snap(snap), .s(s_raw), .lim(48'd0), .hit());
endmodule

`default_nettype wire
