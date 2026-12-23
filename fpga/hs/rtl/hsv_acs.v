// =============================================================================
// hsv_acs.v -- 64-state add-compare-select array, one trellis step per clock
//
// K = 7, CCSDS 171/133 (masks 0o117 / 0o155 on reg = {state, b}, see
// src/expected_bits.v). State after a step = reg[5:0]; state s is entered from
// p0 = s>>1 and p1 = (s>>1)|32.
//
// The loop is retimed to compare-select-ADD: the registers hold, per state s,
// the two candidates
//     A[s] = M[p0] + bm(p0 -> s),   B[s] = M[p1] + bm(p1 -> s)
// so that the selected metric M[s] = min(A[s], B[s]) needs no storage and the
// select merges into the LUT in front of the next add (one LUT per bit, the
// carry chain behind it). 21 LUTs per state with 8-bit metrics: compare 5
// (hsv_less8), two adds of 8.
//
// Metrics are W bits and wrap. For this code and branch costs of at most MAG
// per code bit, two candidates that are compared never differ by more than
// 10*MAG (d_free paths; the metric spread itself is at most 8*MAG, see
// fpga/hs/model/hsv_model.cpp "spread"). With MAG = 7 that is 70 < 2^(W-1) =
// 128 for W = 8, so the sign of (B - A) mod 2^W is the comparison, and nothing
// is ever normalised.
//
// Decision d[s] = 1: B wins (predecessor p1), i.e. B < A; a tie takes A.
//
// ARCH 0  one stream.  compare -> select -> add in one clock (two carry chains).
// ARCH 1  one stream.  Both sums are made while the compare runs and the
//         compare result picks one (speculative add): one carry chain and a
//         mux in the loop, at 7 LUTs per bit and state instead of 3.
// ARCH 2  two interleaved streams (C-slow 2). A register between compare and
//         select-add; the loop is two clocks long and each clock holds one LUT
//         and one carry chain. Clock n belongs to stream n mod 2.
//
// en marks a clock that carries a trellis step. In ARCH 2 a stream that has no
// step in its clock keeps its metrics: the add LUT returns the stream's own
// candidate (delayed copy) and the branch metrics are zero. So the two streams
// are fully independent. clr clears the metrics of the stream in that clock
// (equal metrics: start state unknown).
//
// Timing: costs/en at clock t  ->  bm registers t+3  ->  candidates t+4  ->
// dec/dec_valid at t+6 (all ARCH).
// =============================================================================
`default_nettype none

// less = sign of (b - a) mod 256. Only the borrow is wanted, not the
// difference, so a LUT takes two bits of each operand: 5 LUTs instead of the 8
// of a subtractor, with one carry stage per LUT and so a shorter chain.
// Synthesis does not find that by itself, hence the primitives; simulation
// sees the subtraction (sim/tb_less8.v compares the two for all operands).
module hsv_less8 (
    input  wire [7:0] a,
    input  wire [7:0] b,
    output wire       less
);
`ifdef SYNTHESIS
    // O5: a borrow is made in this pair of bits; O6: the pairs are equal, so
    // the borrow from below goes on
    function [63:0] pair_init;
        input dummy;
        integer i;
        reg al, bl, ah, bh;
        begin
            for (i = 0; i < 32; i = i + 1) begin
                {bh, ah, bl, al} = i[3:0];
                pair_init[i]      = (ah & ~bh) | ((ah == bh) & al & ~bl);
                pair_init[32 + i] = (ah == bh) & (al == bl);
            end
        end
    endfunction
    localparam [63:0] PAIR = pair_init(1'b0);
    wire [3:0] p, g, c, nc0;
    wire [3:0] o1, c1;
    LUT6_2 #(.INIT(PAIR)) u_l0 (.O6(p[0]), .O5(g[0]), .I0(a[0]), .I1(b[0]), .I2(1'b0), .I3(1'b0), .I4(1'b0), .I5(1'b1));
    LUT6_2 #(.INIT(PAIR)) u_l1 (.O6(p[1]), .O5(g[1]), .I0(a[1]), .I1(b[1]), .I2(a[2]), .I3(b[2]), .I4(1'b0), .I5(1'b1));
    LUT6_2 #(.INIT(PAIR)) u_l2 (.O6(p[2]), .O5(g[2]), .I0(a[3]), .I1(b[3]), .I2(a[4]), .I3(b[4]), .I4(1'b0), .I5(1'b1));
    LUT6_2 #(.INIT(PAIR)) u_l3 (.O6(p[3]), .O5(g[3]), .I0(a[5]), .I1(b[5]), .I2(a[6]), .I3(b[6]), .I4(1'b0), .I5(1'b1));
    CARRY4 u_c0 (.CO(c), .O(nc0), .CI(1'b0), .CYINIT(1'b0), .DI(g), .S(p));
    CARRY4 u_c1 (.CO(c1), .O(o1), .CI(c[3]), .CYINIT(1'b0), .DI(4'b0000), .S({3'b000, a[7] ^ b[7]}));
    assign less = o1[0];
`else
    wire [7:0] diff = b - a;
    assign less = diff[7];
`endif
endmodule

module hsv_acs #(
    parameter ARCH = 2,
    parameter W    = 8,
    parameter COPY = 1             // ARCH 2: a copy of the candidates per user
) (
    input  wire        clk,
    input  wire        clr,        // with en timing: clear metrics instead of a step
    input  wire        en,
    input  wire [2:0]  k0a,        // cost of code bit 0 = 0   (all four 0 when !en)
    input  wire [2:0]  k0b,        // cost of code bit 0 = 1
    input  wire [2:0]  k1a,        // cost of code bit 1 = 0
    input  wire [2:0]  k1b,        // cost of code bit 1 = 1
    output reg  [63:0] dec = 64'd0,
    output reg         dec_valid = 1'b0
);
    localparam NG = 16;            // copies of the branch metrics, one per 4 states

    function [1:0] code;           // {c0, c1} of the branch p -> (p<<1|b)
        input [5:0] p;
        input       b;
        reg [6:0] r;
        begin
            r = {p, b};
            code = {^(r & 7'o117), ^(r & 7'o155)};
        end
    endfunction

    // ---------------------------------------------------------------- branch metrics
    // bm[c], c = {c0, c1}: 0..14. One registered copy per group of four states.
    wire [3:0] bm_n0 = {1'b0, k0a} + {1'b0, k1a};
    wire [3:0] bm_n1 = {1'b0, k0a} + {1'b0, k1b};
    wire [3:0] bm_n2 = {1'b0, k0b} + {1'b0, k1a};
    wire [3:0] bm_n3 = {1'b0, k0b} + {1'b0, k1b};

    // The sums are registered once, then fanned out over two more register
    // stages (4 copies, then one per group of states / per state): the copies
    // sit all over the array and the wires to them need a clock of their own.
    reg [15:0] bm_c = 16'd0;
    reg        en_c = 1'b0, clr_c = 1'b0;
    (* keep = "true" *) reg [15:0] bm_q [0:3];
    (* keep = "true" *) reg [3:0]  en_q = 4'd0, clr_q = 4'd0;
    (* keep = "true" *) reg [15:0] bm_r [0:NG-1];
    (* keep = "true" *) reg [63:0] en_r  = 64'd0;     // one per state
    (* keep = "true" *) reg [NG-1:0] clr_r = {NG{1'b0}};
    reg en_v = 1'b0;
    integer gi;
    initial begin
        for (gi = 0; gi < NG; gi = gi + 1) bm_r[gi] = 16'd0;
        for (gi = 0; gi < 4; gi = gi + 1)  bm_q[gi] = 16'd0;
    end
    always @(posedge clk) begin
        bm_c  <= {bm_n3, bm_n2, bm_n1, bm_n0};
        en_c  <= en & ~clr;
        clr_c <= clr;
        for (gi = 0; gi < 4; gi = gi + 1) bm_q[gi] <= bm_c;
        en_q  <= {4{en_c}};
        clr_q <= {4{clr_c}};
        for (gi = 0; gi < NG; gi = gi + 1) bm_r[gi] <= bm_q[gi / 4];
        for (gi = 0; gi < 64; gi = gi + 1) en_r[gi] <= en_q[gi / 16];
        for (gi = 0; gi < NG; gi = gi + 1) clr_r[gi] <= clr_q[gi / 4];
        en_v  <= en_q[0];
    end

    // ---------------------------------------------------------------- candidates
    reg  [W*64-1:0] a1 = {(W*64){1'b0}}, b1 = {(W*64){1'b0}};
    wire [63:0]     d;                 // compare of a1/b1, combinational
    reg             v1 = 1'b0;         // a1/b1 were loaded by a step at the last edge

    genvar s;
    generate
        for (s = 0; s < 64; s = s + 1) begin : g_cmp
            if (W == 8) begin : g_w8
                hsv_less8 u_less (.a(a1[W*s +: W]), .b(b1[W*s +: W]), .less(d[s]));
            end else begin : g_w
                wire [W-1:0] diff = b1[W*s +: W] - a1[W*s +: W];
                assign d[s] = diff[W-1];
            end
        end
    endgenerate

    always @(posedge clk) v1 <= en_v;

    generate
        if (ARCH == 2) begin : g_cslow2
            // ring: a1/b1 -(compare)-> copies/d2 -(select, add)-> a1/b1
            //
            // A state's candidates are needed, one clock later, by its two
            // successors and by itself (hold). COPY = 1: each user has its
            // own copy (pa0..ob below), so that the copy can sit next to the
            // adder that reads it and the long wire between a state and its
            // successor is a wire between two registers; only the decision
            // d2 still has to travel inside the select-add clock. COPY = 0:
            // one copy per state, 2048 flip-flops less and a few percent
            // slower (the choice when many cores have to share the device).
            reg [63:0]     d2 = 64'd0;
            reg            v2 = 1'b0;
            always @(posedge clk) begin
                d2 <= d; v2 <= v1;
                dec <= d2; dec_valid <= v2;
            end
            reg [W*64-1:0] a2 = {(W*64){1'b0}}, b2 = {(W*64){1'b0}};
            if (COPY == 0) begin : g_one
                always @(posedge clk) begin a2 <= a1; b2 <= b1; end
            end
            for (s = 0; s < 64; s = s + 1) begin : g_st
                localparam P0 = s >> 1;
                localparam P1 = (s >> 1) | 32;
                localparam [1:0] CA = code(P0, s & 1);
                localparam [1:0] CB = code(P1, s & 1);
                wire [W-1:0] ua0, ub0, ua1, ub1, uoa, uob;
                if (COPY != 0) begin : g_cp
                    (* dont_touch = "true" *) reg [W-1:0] pa0 = {W{1'b0}}, pb0 = {W{1'b0}};   // candidates of P0
                    (* dont_touch = "true" *) reg [W-1:0] pa1 = {W{1'b0}}, pb1 = {W{1'b0}};   // candidates of P1
                    (* dont_touch = "true" *) reg [W-1:0] oa = {W{1'b0}}, ob = {W{1'b0}};     // the state's own
                    always @(posedge clk) begin
                        pa0 <= a1[W*P0 +: W]; pb0 <= b1[W*P0 +: W];
                        pa1 <= a1[W*P1 +: W]; pb1 <= b1[W*P1 +: W];
                        oa  <= a1[W*s +: W];  ob  <= b1[W*s +: W];
                    end
                    assign ua0 = pa0; assign ub0 = pb0; assign ua1 = pa1; assign ub1 = pb1;
                    assign uoa = oa;  assign uob = ob;
                end else begin : g_sh
                    assign ua0 = a2[W*P0 +: W]; assign ub0 = b2[W*P0 +: W];
                    assign ua1 = a2[W*P1 +: W]; assign ub1 = b2[W*P1 +: W];
                    assign uoa = a2[W*s +: W];  assign uob = b2[W*s +: W];
                end
                wire [W-1:0] ma  = d2[P0] ? ub0 : ua0;
                wire [W-1:0] mb  = d2[P1] ? ub1 : ua1;
                wire [3:0]   bma = bm_r[s >> 2][4*CA +: 4];
                wire [3:0]   bmb = bm_r[s >> 2][4*CB +: 4];
                wire [W-1:0] xa  = en_r[s] ? ma : uoa;
                wire [W-1:0] xb  = en_r[s] ? mb : uob;
                always @(posedge clk) begin
                    if (clr_r[s >> 2]) begin
                        a1[W*s +: W] <= {W{1'b0}};
                        b1[W*s +: W] <= {W{1'b0}};
                    end else begin
                        a1[W*s +: W] <= xa + {{(W-4){1'b0}}, bma};
                        b1[W*s +: W] <= xb + {{(W-4){1'b0}}, bmb};
                    end
                end
            end
        end else begin : g_single
            // one stream: decisions straight from the candidates
            reg [63:0] dq = 64'd0;
            reg        vq = 1'b0;
            always @(posedge clk) begin
                dq <= d; vq <= v1;
                dec <= dq; dec_valid <= vq;
            end
            for (s = 0; s < 64; s = s + 1) begin : g_st
                localparam P0 = s >> 1;
                localparam P1 = (s >> 1) | 32;
                localparam [1:0] CA = code(P0, s & 1);
                localparam [1:0] CB = code(P1, s & 1);
                wire [3:0]   bma = bm_r[s >> 2][4*CA +: 4];
                wire [3:0]   bmb = bm_r[s >> 2][4*CB +: 4];
                wire [W-1:0] na, nb;
                if (ARCH == 1) begin : g_spec
                    // keep: synthesis would otherwise share the adders behind
                    // the mux again, which is ARCH 0
                    (* keep = "true" *) wire [W-1:0] saa = a1[W*P0 +: W] + {{(W-4){1'b0}}, bma};
                    (* keep = "true" *) wire [W-1:0] sab = b1[W*P0 +: W] + {{(W-4){1'b0}}, bma};
                    (* keep = "true" *) wire [W-1:0] sba = a1[W*P1 +: W] + {{(W-4){1'b0}}, bmb};
                    (* keep = "true" *) wire [W-1:0] sbb = b1[W*P1 +: W] + {{(W-4){1'b0}}, bmb};
                    assign na = d[P0] ? sab : saa;
                    assign nb = d[P1] ? sbb : sba;
                end else begin : g_plain
                    wire [W-1:0] ma = d[P0] ? b1[W*P0 +: W] : a1[W*P0 +: W];
                    wire [W-1:0] mb = d[P1] ? b1[W*P1 +: W] : a1[W*P1 +: W];
                    assign na = ma + {{(W-4){1'b0}}, bma};
                    assign nb = mb + {{(W-4){1'b0}}, bmb};
                end
                always @(posedge clk) begin
                    if (clr_r[s >> 2]) begin
                        a1[W*s +: W] <= {W{1'b0}};
                        b1[W*s +: W] <= {W{1'b0}};
                    end else if (en_r[s]) begin
                        a1[W*s +: W] <= na;
                        b1[W*s +: W] <= nb;
                    end
                end
            end
        end
    endgenerate
endmodule

`default_nettype wire
