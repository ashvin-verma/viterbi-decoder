// =============================================================================
// hsv_awgn.v -- BPSK channel with Gaussian noise for one code bit per clock
//
// The channel of hsv_ber_lane.v for a serial symbol stream: code bit 0 is sent
// as +gain, 1 as -gain, a noise sample times scale is added, the sum is
// quantised to {hard, mag[2:0]}. gain, scale and qmode as in hsv_ber.v
// (quantiser steps, 13 fraction bits; Es/N0 = (gain/scale)^2 / 2). Only the
// cosine half of the Gaussian generator is used: two DSP48s in all.
//
// out_* belongs to the in_* of six clocks before; out_e = the noise flipped the sign.
// =============================================================================
`default_nettype none

module hsv_awgn #(
    parameter [31:0] SALT = 32'd0
) (
    input  wire        clk,
    input  wire        init,          // loads the seeds (one clock later)
    input  wire [31:0] seed,
    input  wire [1:0]  qmode,
    input  wire [16:0] gain,
    input  wire [16:0] scale,
    input  wire        in_v,
    input  wire        in_c,
    output reg         out_v = 1'b0,
    output reg  [3:0]  out_s = 4'd0,
    output reg         out_e = 1'b0
);
    wire [12:0]        fa;
    wire [16:0]        fq, fq_nc;
    wire signed [24:0] n0, n1_nc;
    hsv_ftab u_ftab (.clk(clk), .aa(fa), .qa(fq), .ab(13'd0), .qb(fq_nc));
    (* keep = "true" *) reg [5:0] init_r = 6'h3F;
    always @(posedge clk) init_r <= {6{init}};
    hsv_gauss #(.SALT(SALT)) u_gauss (.clk(clk), .init(init_r), .seed(seed),
                                      .f_addr(fa), .f_data(fq), .n0(n0), .n1(n1_nc));

    reg signed [47:0]  c_pos = 48'sd0, c_neg = 48'sd0;
    reg signed [17:0]  sc = 18'sd0;
    reg [1:0]          qm = 2'd0;
    wire signed [47:0] g48 = $signed({11'd0, gain, 20'd0});
    wire signed [47:0] rnd = (qmode == 2'd0) ? 48'sd4294967296 : 48'sd0;
    always @(posedge clk) begin
        c_pos <= rnd + g48;
        c_neg <= rnd - g48;
        sc    <= $signed({1'b0, scale});
        qm    <= qmode;
    end

    (* use_dsp = "yes" *) reg signed [24:0] na = 25'sd0;
    (* use_dsp = "yes" *) reg signed [17:0] sb = 18'sd0;
    (* use_dsp = "yes" *) reg signed [42:0] m  = 43'sd0;
    (* use_dsp = "yes" *) reg signed [47:0] cc = 48'sd0, p = 48'sd0;
    reg signed [47:0] cs = 48'sd0;
    (* dont_touch = "true" *) reg [9:0] pq = 10'd0;      // fabric register behind the DSP
    reg [5:0] q = 6'd0;
    reg [4:0] v = 5'd0, c = 5'd0;

    // the quantiser of hsv_ber_lane.v
    function [5:0] qa;
        input [9:0] x;
        input [1:0] mode;
        reg neg, inr;
        begin
            neg = x[9];
            if (mode == 2'd0) inr = neg ? (&x[8:3] && x[2:0] != 3'd0) : ~|x[8:3];
            else              inr = neg ? (&x[8:2]) : ~|x[8:2];
            qa = {neg, inr, mode[1], x[2:0]};
        end
    endfunction
    function [3:0] qb;
        input [5:0] a;
        input       mode0;
        reg [2:0] mag;
        begin
            if (a[3])            mag = 3'd7;
            else if (!a[4])      mag = 3'd7;
            else if (!mode0)     mag = a[5] ? (3'd0 - a[2:0]) : a[2:0];
            else                 mag = a[5] ? {~a[1:0], 1'b1} : {a[1:0], 1'b1};
            qb = {a[5], mag};
        end
    endfunction

    always @(posedge clk) begin
        na <= n0; sb <= sc; cs <= in_c ? c_neg : c_pos;   // 1
        m  <= na * sb;      cc <= cs;                     // 2
        p  <= m + cc;                                     // 3
        pq <= p[42:33];                                   // 4
        q  <= qa(pq, qm);                                 // 5
        out_s <= qb(q, qm[0]);                            // 6
        v <= {v[3:0], in_v}; c <= {c[3:0], in_c};
        out_v <= v[4];
        out_e <= v[4] & (q[5] ^ c[4]);
    end
endmodule

`default_nettype wire
