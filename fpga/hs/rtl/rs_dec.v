// =============================================================================
// rs_dec.v -- CCSDS Reed-Solomon (255,223) decoder, 16 correctable symbols
//
// GF(2^8) with field polynomial x^8+x^7+x^2+x+1 (0x187); generator roots
// alpha^(11*(112+j)), j = 0..31 (CCSDS 131.0-B, E = 16, the code of
// src/ccsds_tx.v). Bytes are taken and given in the dual basis (dual = 1, what
// CCSDS puts on the wire) or in the conventional basis (dual = 0). The
// reference is fpga/hs/model/rs_ref.py; the encoder and the basis tables are
// those of fpga/zynq_zc7020/validate/ccsds_ref.py.
//
// Interface: a valid-only byte stream in, 255 bytes per codeword in the order
// transmitted (223 data, 32 parity), in_first with the first byte. Gaps are
// allowed anywhere and codewords may follow each other with no gap at all,
// for ever: there is no back-pressure and none is needed. in_first restarts
// the byte count, so a codeword that is cut off is dropped without trace.
// Valid bytes after the 255th and before the next in_first are ignored.
//
// Out comes every complete codeword as one unbroken burst of 255 bytes,
// out_first with the first and out_last with the last, a fixed 497 clocks
// after its last byte went in. Symbols in error are corrected. out_fail = 1:
// more than 16 symbols were wrong and it was noticed (the decoder found no
// codeword within 16 symbols); the bytes then come out as they went in.
// out_nerr is the number of symbols corrected, 0 with out_fail. out_fail and
// out_nerr hold from out_first to out_last.
//
// How it works. Four stages, each done within the 255 clocks that separate
// two codewords at the least, so codewords follow each other through them:
//
//  1. Syndromes S_j = r(beta^(112+j)), beta = alpha^11, by Horner's rule as
//     the bytes arrive: 32 constant multipliers. The received bytes also go to
//     a 4-codeword block RAM.
//
//  2. Key equation by the reformulated inversionless Berlekamp-Massey
//     algorithm (RiBM, Sarwate and Shanbhag 2001): 49 cells d[i], t[i], and 32
//     iterations of
//         d[i] <= gamma*d[i+1] + d[0]*t[i]         (d[49] = 0)
//         if (d[0] != 0 and k >= 0)  t[i] <= d[i+1], gamma <= d[0], k <= -k-1
//         else                       k <= k+1
//     from d = t = {S_0..S_31, 0 x 16, 1}. It ends with the locator in
//     d[16..32], the high half of S*Lambda in d[0..15], and L = (32-k)/2
//     errors. The 49 cells are folded onto 7 processing elements of two
//     multipliers each: the cells stand in shift registers that move 7 places
//     a clock (wiring only), the elements work on the head and write to the
//     tail, and after 7 clocks an iteration is done and every cell is back in
//     its place. One pass to load, 32 passes to iterate: 231 clocks.
//
//  3. Chien search over the 255 positions: for the byte transmitted as number
//     k, y = beta^(k+1),
//         root   iff  sum_j lam[j] y^j = 0
//         value  =    sum_j omh[j] y^(j+144)  /  sum_(j odd) lam[j] y^j
//     (33 constant multipliers, one table for the inverse, one multiplier).
//     The search starts at y = 1, which is the last byte (k = 254), so that
//     the cells load the coefficients as they are and the 255 evaluations fit
//     between two loads; k = 0, 1, ... follow. The error values go to a second
//     RAM by position. The roots are counted: the result stands only if their
//     number is L and L <= 16.
//
//  4. Output: received byte + error value (unless the codeword failed).
//
// Timing: an input meets at most one LUT before a register (dual, a setting
// that must not change while codewords are inside, goes into the basis
// conversions). No path holds more than a processing element (two general
// GF(2^8) multipliers side by side and the sum of their outputs, three to
// four LUT levels); everything else is one multiplier or an XOR network of
// two levels. Memories are inferred (hsv_sdpram of hsv_prim.v); there are no
// vendor primitives. No read whose data is used falls on an address in the
// clock that writes it (sim/tb_rs_dec.v checks that).
//
// rst (synchronous, one clock is enough) drops every codeword inside, also
// one that is on its way out, and inputs are not taken while it is high.
// =============================================================================
`default_nettype none

module rs_dec #(
    parameter MEM_STYLE = "block",       // codeword and error-value memories
    parameter INV_STYLE = "block"        // 256 x 8 inverse table: "block" or "distributed"
) (
    input  wire       clk,
    input  wire       rst,        // synchronous
    input  wire       dual,       // 1: bytes in and out are in the CCSDS dual basis; 0: conventional basis
    input  wire       in_valid,   // valid-only stream, gaps allowed anywhere
    input  wire       in_first,   // with the first byte of a codeword; restarts the block counter
    input  wire [7:0] in_byte,    // 255 bytes per codeword, data first, as transmitted
    output reg        out_valid,  // corrected codeword, all 255 bytes in order
    output reg        out_first,
    output reg        out_last,
    output reg  [7:0] out_byte,
    output reg        out_fail,   // uncorrectable (more than 16 errors detected); bytes are passed through unchanged
    output reg  [4:0] out_nerr    // number of symbols corrected (0..16), 0 when out_fail
);
    // ---------------------------------------------------------------- field
    function [7:0] gf_mul;              // a*b; a constant b folds into XORs
        input [7:0] a;
        input [7:0] b;
        integer i;
        reg [7:0] p, aa;
        begin
            p = 8'd0; aa = a;
            for (i = 0; i < 8; i = i + 1) begin
                if (b[i]) p = p ^ aa;
                aa = {aa[6:0], 1'b0} ^ (aa[7] ? 8'h87 : 8'h00);
            end
            gf_mul = p;
        end
    endfunction

    function [7:0] gf_exp;              // alpha^n
        input integer n;
        integer i;
        reg [7:0] v;
        begin
            v = 8'd1;
            for (i = 0; i < n; i = i + 1) v = {v[6:0], 1'b0} ^ (v[7] ? 8'h87 : 8'h00);
            gf_exp = v;
        end
    endfunction

    function [7:0] gf_inv;              // a^254 (0 for 0)
        input [7:0] a;
        integer i;
        reg [7:0] s, r;
        begin
            s = gf_mul(a, a); r = s;                    // a^2
            for (i = 0; i < 6; i = i + 1) begin         // times a^4 ... a^128
                s = gf_mul(s, s);
                r = gf_mul(r, s);
            end
            gf_inv = r;
        end
    endfunction

    // Berlekamp's dual basis <-> conventional basis (linear maps)
    function [7:0] to_conv;
        input [7:0] x;
        begin
            to_conv = (x[0] ? 8'hcc : 8'h00) ^ (x[1] ? 8'hac : 8'h00) ^ (x[2] ? 8'h79 : 8'h00) ^
                      (x[3] ? 8'hf0 : 8'h00) ^ (x[4] ? 8'hfd : 8'h00) ^ (x[5] ? 8'h2e : 8'h00) ^
                      (x[6] ? 8'h42 : 8'h00) ^ (x[7] ? 8'hc5 : 8'h00);
        end
    endfunction
    function [7:0] to_dual;
        input [7:0] x;
        begin
            to_dual = (x[0] ? 8'h7b : 8'h00) ^ (x[1] ? 8'haf : 8'h00) ^ (x[2] ? 8'h99 : 8'h00) ^
                      (x[3] ? 8'hfa : 8'h00) ^ (x[4] ? 8'h86 : 8'h00) ^ (x[5] ? 8'hec : 8'h00) ^
                      (x[6] ? 8'hef : 8'h00) ^ (x[7] ? 8'h8d : 8'h00);
        end
    endfunction

    genvar g;
    integer q, qs, qr;

    // ================================================================ 1. input, syndromes
    reg       v1 = 1'b0, f1 = 1'b0, v2 = 1'b0, f2 = 1'b0;
    reg [7:0] b1 = 8'd0, b2 = 8'd0;       // byte as received
    reg [7:0] c2 = 8'd0;                  // byte in the conventional basis
    reg       sclr = 1'b1;                // clear the syndrome cells: a first byte is one stage away
    reg       active = 1'b0, c254 = 1'b0; // c254: cnt == 254
    reg [7:0] cnt = 8'd0;
    reg [1:0] slot = 2'd0, s_kes = 2'd0;
    reg       syn_done = 1'b0;

    wire       acc  = v2 & (f2 | active);
    wire [7:0] idx  = f2 ? 8'd0 : cnt;
    wire       last = v2 & ~f2 & active & c254;

    always @(posedge clk) begin
        v1 <= in_valid & ~rst; f1 <= in_first; b1 <= in_byte;      // nothing is taken during reset
        sclr <= rst | (in_valid & in_first);
        v2 <= v1 & ~rst; f2 <= f1; b2 <= b1;
        c2 <= dual ? to_conv(b1) : b1;
        syn_done <= last & ~rst;
        if (last) s_kes <= slot;
        if (rst) begin
            active <= 1'b0; cnt <= 8'd0; c254 <= 1'b0; slot <= 2'd0;
        end else if (acc) begin
            cnt    <= idx + 8'd1;
            c254   <= ~f2 & (cnt == 8'd253);
            active <= ~last;
            if (last) slot <= slot + 2'd1;
        end
    end

    // received bytes, four codewords deep
    reg        w_we = 1'b0;
    reg [9:0]  w_a = 10'd0;
    reg [7:0]  w_d = 8'd0;
    always @(posedge clk) begin
        w_we <= acc & ~rst;
        w_a  <= {slot, idx};
        w_d  <= b2;
    end

    // syndrome cells; hsyn takes the finished syndromes while the cells clear
    // for a codeword that may follow at once
    reg [7:0] syn  [0:31];
    reg [7:0] hsyn [0:31];
    generate
        for (g = 0; g < 32; g = g + 1) begin : g_syn
            localparam [7:0] CS = gf_exp((11 * (112 + g)) % 255);
            wire [7:0] nx = gf_mul(syn[g], CS) ^ c2;
            initial syn[g] = 8'd0;
            always @(posedge clk) begin
                if (sclr)     syn[g] <= 8'd0;
                else if (acc) syn[g] <= nx;
                if (last)     hsyn[g] <= nx;
            end
        end
    endgenerate

    // ================================================================ 2. key equation
    (* srl_style = "srl_reg" *) reg [7:0] dd [0:48];
    (* srl_style = "srl_reg" *) reg [7:0] tt [0:48];
    (* keep = "true" *) reg [7:0] gam_r [0:6];      // gamma, one copy per element
    (* keep = "true" *) reg [7:0] d0_r  [0:6];      // d[0] of this iteration
    reg [7:0] gam6z = 8'd0;                         // gamma of element 6, 0 in the last clock of a
                                                    // pass: its d[i+1] is then d[49] = 0
    reg [7:0] ldg_r [0:6];                          // load values (0 outside the load pass)
    reg       kes_run = 1'b0, ld_pass = 1'b0, z6 = 1'b0, sel_r = 1'b0;
    reg [5:0] pass = 6'd0;                          // 0: load, 1..32: iterations
    reg [2:0] ph = 3'd0;                            // clock within a pass, 0..6
    reg signed [6:0] k_r = 7'sd0, kn_r = 7'sd0;
    reg [7:0] d0n = 8'd0;
    reg       nz_n = 1'b0;
    reg [5:0] cap = 6'd0;                           // last iteration: clock ph = c has cap[c]

    wire        bnd = kes_run & z6;                 // last clock of a pass
    wire [55:0] pe_f, tn_f;                         // new d / t of the 7 cells at the head
    wire [2:0]  lcn = syn_done ? 3'd0 : ph + 3'd1;  // load clock that comes next
    wire        ldn = syn_done | (kes_run & ld_pass & ~z6);

    always @(posedge clk) begin
        if (rst) begin
            kes_run <= 1'b0; ld_pass <= 1'b0; z6 <= 1'b0; pass <= 6'd0; ph <= 3'd0;
        end else if (syn_done) begin
            kes_run <= 1'b1; ld_pass <= 1'b1; z6 <= 1'b0; pass <= 6'd0; ph <= 3'd0;
        end else if (kes_run) begin
            ph <= z6 ? 3'd0 : ph + 3'd1;
            z6 <= (ph == 3'd5);
            if (z6) begin
                pass    <= pass + 6'd1;
                ld_pass <= 1'b0;
                if (pass == 6'd32) kes_run <= 1'b0;
            end
        end
        cap <= rst ? 6'd0 : {cap[4:0], bnd & (pass == 6'd31)};

        if (syn_done)                   gam6z <= 8'd0;
        else if (bnd)                   gam6z <= ld_pass ? 8'd1 : (sel_r ? d0_r[6] : gam_r[6]);
        else if (kes_run && ph == 3'd5) gam6z <= 8'd0;

        kn_r <= sel_r ? ~k_r : k_r + 7'sd1;         // k after this iteration
        if (kes_run && ph == 3'd0) d0n <= pe_f[7:0];
        nz_n <= |d0n;
        if (bnd) begin
            if (ld_pass) begin k_r <= 7'sd0; sel_r <= nz_n; end
            else         begin k_r <= kn_r;  sel_r <= nz_n & ~kn_r[6]; end
        end
    end

    generate
        for (g = 0; g < 7; g = g + 1) begin : g_pe
            wire [7:0] gam = (g == 6) ? gam6z : gam_r[g];
            wire [7:0] din = (g == 6 && z6) ? 8'd0 : dd[g + 1];     // d[49] = 0
            assign pe_f[8*g +: 8] = gf_mul(gam, dd[g + 1]) ^ gf_mul(d0_r[g], tt[g]) ^ ldg_r[g];
            assign tn_f[8*g +: 8] = ld_pass ? ldg_r[g] : (sel_r ? din : tt[g]);

            reg [7:0] ldv;
            always @(*) begin
                case (lcn)
                    3'd0:    ldv = hsyn[g];
                    3'd1:    ldv = hsyn[7 + g];
                    3'd2:    ldv = hsyn[14 + g];
                    3'd3:    ldv = hsyn[21 + g];
                    3'd4:    ldv = (28 + g <= 31) ? hsyn[(28 + g) & 31] : 8'd0;
                    3'd6:    ldv = (g == 6) ? 8'd1 : 8'd0;          // cell 48
                    default: ldv = 8'd0;
                endcase
            end
            initial begin gam_r[g] = 8'd0; d0_r[g] = 8'd0; ldg_r[g] = 8'd0; end
            always @(posedge clk) begin
                ldg_r[g] <= ldn ? ldv : 8'd0;
                if (syn_done) begin
                    gam_r[g] <= 8'd0; d0_r[g] <= 8'd0;              // elements give 0 while loading
                end else if (bnd) begin
                    gam_r[g] <= ld_pass ? 8'd1 : (sel_r ? d0_r[g] : gam_r[g]);
                    d0_r[g]  <= d0n;
                end
            end
        end
    endgenerate

    always @(posedge clk) begin
        for (qs = 0; qs < 42; qs = qs + 1) begin
            dd[qs] <= dd[qs + 7];
            tt[qs] <= tt[qs + 7];
        end
        for (qs = 0; qs < 7; qs = qs + 1) begin
            dd[42 + qs] <= pe_f[8*qs +: 8];
            tt[42 + qs] <= tn_f[8*qs +: 8];
        end
    end

    // results, taken from the elements during the last iteration:
    // hl[0..15] = high half of S*Lambda, hl[16..32] = locator
    reg [7:0] hl [0:32];
    generate
        for (g = 0; g < 33; g = g + 1) begin : g_hl
            always @(posedge clk) if (cap[g / 7]) hl[g] <= pe_f[8*(g % 7) +: 8];
        end
    endgenerate

    // ================================================================ 3. Chien search, error values
    wire       ch_load = cap[5];
    reg        ch_v = 1'b0;
    reg [7:0]  ch_k = 8'd0;                         // evaluation number: y = beta^ch_k
    reg [7:0]  ch_w = 8'd0;                         // its byte position: 254, 0, 1, ... 253
    reg [1:0]  s_ch = 2'd0;
    reg        lc_fail = 1'b0;
    reg [4:0]  lc_l = 5'd0;
    always @(posedge clk) begin
        if (rst) ch_v <= 1'b0;
        else if (ch_load) begin
            ch_v <= 1'b1; ch_k <= 8'd0; ch_w <= 8'd254;
        end else if (ch_v) begin
            if (ch_k == 8'd254) ch_v <= 1'b0;
            ch_k <= ch_k + 8'd1;
            ch_w <= (ch_k == 8'd0) ? 8'd0 : ch_w + 8'd1;
        end
        if (ch_load) begin
            s_ch    <= s_kes;
            lc_fail <= kn_r[6];                     // k < 0: more than 16 errors
            lc_l    <= 5'd16 - kn_r[5:1];           // L = (32 - k) / 2
        end
    end

    reg [8*17-1:0] lam_c = {(8*17){1'b0}};          // lam[j] * y^j,  y = beta^ch_k
    reg [8*16-1:0] om_c  = {(8*16){1'b0}};          // omh[j] * y^(j+144)
    generate
        for (g = 0; g < 17; g = g + 1) begin : g_lam
            localparam [7:0] CL = gf_exp((11 * g) % 255);
            always @(posedge clk) if (ch_load | ch_v)
                lam_c[8*g +: 8] <= ch_load ? hl[16 + g] : gf_mul(lam_c[8*g +: 8], CL);
        end
        for (g = 0; g < 16; g = g + 1) begin : g_om
            localparam [7:0] CW = gf_exp((11 * (g + 144)) % 255);
            always @(posedge clk) if (ch_load | ch_v)
                om_c[8*g +: 8] <= ch_load ? hl[g] : gf_mul(om_c[8*g +: 8], CW);
        end
    endgenerate

    reg [7:0] lam_sum, lo_sum, w_sum;
    always @(*) begin
        lam_sum = 8'd0; lo_sum = 8'd0; w_sum = 8'd0;
        for (q = 0; q < 17; q = q + 1) begin
            lam_sum = lam_sum ^ lam_c[8*q +: 8];
            if (q % 2 == 1) lo_sum = lo_sum ^ lam_c[8*q +: 8];
        end
        for (q = 0; q < 16; q = q + 1) w_sum = w_sum ^ om_c[8*q +: 8];
    end

    (* rom_style = INV_STYLE *) reg [7:0] inv_rom [0:255];
    initial for (qr = 0; qr < 256; qr = qr + 1) inv_rom[qr] = gf_inv(qr[7:0]);

    // pipeline: sums | root, inverse | table output register | multiply | write
    reg        a_v = 1'b0, b_v = 1'b0, c_v = 1'b0, d_v = 1'b0;
    reg [7:0]  a_k = 8'd0, b_k = 8'd0, c_k = 8'd0, d_k = 8'd0;
    reg [7:0]  a_w = 8'd0, b_w = 8'd0, c_w = 8'd0, d_w = 8'd0;
    reg [1:0]  a_s = 2'd0, b_s = 2'd0, c_s = 2'd0, d_s = 2'd0;
    reg [7:0]  a_lam = 8'd0, a_lo = 8'd0, a_om = 8'd0, b_om = 8'd0, c_om = 8'd0;
    reg        b_root = 1'b0, c_root = 1'b0, d_root = 1'b0;
    reg [7:0]  inv_q = 8'd0, inv_q2 = 8'd0, ev = 8'd0;
    reg        e_we = 1'b0;
    reg [8:0]  e_wa = 9'd0;
    reg [7:0]  e_wd = 8'd0;
    reg [4:0]  nroot = 5'd0, l_d = 5'd0;
    reg        lf_d = 1'b0, fin = 1'b0;
    reg [1:0]  fin_s = 2'd0;
    reg        fail_r = 1'b0;
    reg [4:0]  nerr_r = 5'd0;
    wire       fail_n = lf_d | (nroot != l_d);

    always @(posedge clk) begin
        a_v <= ch_v & ~rst; a_k <= ch_k; a_w <= ch_w; a_s <= s_ch;
        a_lam <= lam_sum; a_lo <= lo_sum; a_om <= w_sum;

        b_v <= a_v & ~rst; b_k <= a_k; b_w <= a_w; b_s <= a_s;
        b_root <= (a_lam == 8'd0); inv_q <= inv_rom[a_lo]; b_om <= a_om;

        c_v <= b_v & ~rst; c_k <= b_k; c_w <= b_w; c_s <= b_s;
        c_root <= b_root; inv_q2 <= inv_q; c_om <= b_om;

        d_v <= c_v & ~rst; d_k <= c_k; d_w <= c_w; d_s <= c_s;
        d_root <= c_root; ev <= gf_mul(c_om, inv_q2);

        e_we <= d_v & ~rst;
        e_wa <= {d_s[0], d_w};
        e_wd <= d_root ? (dual ? to_dual(ev) : ev) : 8'd0;
        if (d_v) begin
            if (d_k == 8'd0) begin
                nroot <= {4'd0, d_root}; l_d <= lc_l; lf_d <= lc_fail;
            end else if (d_root && nroot != 5'd31)
                nroot <= nroot + 5'd1;
        end
        fin <= d_v & (d_k == 8'd254) & ~rst;
        fin_s <= d_s;
        if (fin) begin
            fail_r <= fail_n;
            nerr_r <= fail_n ? 5'd0 : l_d;
        end
    end

    // ================================================================ 4. output
    reg        o_v = 1'b0, p1_v = 1'b0, p2_v = 1'b0;
    reg [7:0]  o_k = 8'd0, p1_k = 8'd0, p2_k = 8'd0;
    reg [1:0]  o_s = 2'd0;
    reg        p1_fail = 1'b0, p2_fail = 1'b0;
    reg [4:0]  p1_nerr = 5'd0, p2_nerr = 5'd0;
    wire [7:0] cw_q, er_q;

    hsv_sdpram #(.AW(10), .DW(8), .OREG(1), .STYLE(MEM_STYLE)) u_cw
        (.clk(clk), .we(w_we), .wa(w_a), .wd(w_d), .ra({o_s, o_k}), .rd(cw_q));
    hsv_sdpram #(.AW(9), .DW(8), .OREG(1), .STYLE(MEM_STYLE)) u_err
        (.clk(clk), .we(e_we), .wa(e_wa), .wd(e_wd), .ra({o_s[0], o_k}), .rd(er_q));

    initial begin
        out_valid = 1'b0; out_first = 1'b0; out_last = 1'b0;
        out_byte = 8'd0; out_fail = 1'b0; out_nerr = 5'd0;
    end
    always @(posedge clk) begin
        if (rst) o_v <= 1'b0;
        else if (fin) begin
            o_v <= 1'b1; o_k <= 8'd0; o_s <= fin_s;
        end else if (o_v) begin
            if (o_k == 8'd254) o_v <= 1'b0;
            o_k <= o_k + 8'd1;
        end
        p1_v <= o_v & ~rst;  p1_k <= o_k; p1_fail <= fail_r;  p1_nerr <= nerr_r;
        p2_v <= p1_v & ~rst; p2_k <= p1_k; p2_fail <= p1_fail; p2_nerr <= p1_nerr;

        out_valid <= p2_v & ~rst;
        out_first <= p2_v & ~rst & (p2_k == 8'd0);
        out_last  <= p2_v & ~rst & (p2_k == 8'd254);
        out_byte  <= p2_fail ? cw_q : (cw_q ^ er_q);
        out_fail  <= p2_fail;
        out_nerr  <= p2_nerr;
    end
endmodule

`default_nettype wire
