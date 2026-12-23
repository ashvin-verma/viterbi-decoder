// =============================================================================
// hsv_tb.v -- survivor memory and traceback, one decoded bit per trellis step
//
// The decision vector of step n (64 bits) goes to entry n of a block RAM that
// is written once and read by two traceback units, so it is kept twice (two
// simple-dual-port RAMs with the same contents).
//
// Steps are grouped into blocks of L. Each unit runs a traceback of 2L steps
// and the two take turns, one starting every L steps: a unit starts in state 0
// at the newest entry of a block, uses the first L entries to converge and
// gives the bits of the block before that. Its bits come out newest first; a
// small RAM turns each block round. A decoded bit therefore has at least L
// steps of survivor history behind it, and the memory holds 4L steps.
//
//   entry read at step n = bL + j by the unit that started at step bL:  bL-1-j
//   decision read at entry e, for the unit's j in [L-6, 2L-7]: bit of time e-6
//
// The traceback recursion s' = {x, s[5:1]}, x = entry[s] is looked ahead so
// that the loop is one LUT: an entry is narrowed from 64 candidates to 1 in
// six steps, each using the decision bit that has just become known (the
// newest bit is the lowest bit of the candidate index of every stage).
//
// C interleaved streams (see hsv_creg): every register of the recursion is a
// C-slow register and holds when its stream has no step in the current clock.
// Memory addresses are {step count of the stream, slot}.
//
// A step gives a bit 4L-1 steps later (out_valid after 4L-1 steps of that
// stream); out_valid follows in_valid by a fixed number of clocks.
// rst: synchronous, at least 12 clocks.
// =============================================================================
`default_nettype none

module hsv_tb #(
    parameter C  = 2,
    parameter L  = 124,            // 4*L + 4 <= 2**AW
    parameter AW = 9,
    parameter LIFO_STYLE = "distributed"
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        in_valid,
    input  wire [63:0] in_dec,
    output reg         out_valid = 1'b0,
    output reg         out_bit = 1'b0
);
    localparam CB   = (C > 1) ? $clog2(C) : 0;
    localparam PHW  = (CB > 0) ? CB : 1;
    localparam AWT  = AW + CB;
    localparam KW   = $clog2(L);
    localparam LAW  = 1 + KW + CB;
    localparam RDL  = 4;           // read side runs this many clocks behind the write side
    localparam XREP = 4;
    localparam [KW-1:0] LM1 = L - 1;
    localparam [KW-1:0] LM2 = L - 2;

    // slot counter
    reg [PHW-1:0] ph = {PHW{1'b0}};
    always @(posedge clk) begin
        if (rst || C == 1 || ph == C - 1) ph <= {PHW{1'b0}};
        else                              ph <= ph + 1'b1;
    end

    // ---------------------------------------------------------------- write side
    wire          w_ev = in_valid & ~rst;
    wire [AW-1:0] wcnt;
    hsv_creg #(.C(C), .W(AW)) u_wcnt (.clk(clk), .rst(rst), .en(w_ev), .d(wcnt + 1'b1), .q(wcnt));

    wire [AWT-1:0] wcnt_x = wcnt;          // zero-extended
    wire [AWT-1:0] ph_x   = (C > 1) ? ph : 1'b0;
    (* shreg_extract = "no" *) reg            w_v = 1'b0;
    (* shreg_extract = "no" *) reg [AWT-1:0]  w_a = {AWT{1'b0}};
    (* shreg_extract = "no" *) reg [63:0]     w_d = 64'd0;
    // two more register stages on the way to the RAMs (one copy each): the
    // block RAM columns are where they are, and their inputs have a long
    // setup time. An entry is read at the earliest 3 clocks after it is in.
    (* shreg_extract = "no" *) reg            w_v1 = 1'b0;
    (* shreg_extract = "no" *) reg [AWT-1:0]  w_a1 = {AWT{1'b0}};
    (* shreg_extract = "no" *) reg [63:0]     w_d1 = 64'd0;
    (* keep = "true" *) reg            w_v2a = 1'b0, w_v2b = 1'b0;
    (* keep = "true" *) reg [AWT-1:0]  w_a2a = {AWT{1'b0}}, w_a2b = {AWT{1'b0}};
    (* keep = "true" *) reg [63:0]     w_d2a = 64'd0, w_d2b = 64'd0;
    always @(posedge clk) begin
        w_v <= w_ev;
        w_a <= (wcnt_x << CB) | ph_x;
        w_d <= in_dec;
        w_v1 <= w_v; w_a1 <= w_a; w_d1 <= w_d;
        w_v2a <= w_v1; w_a2a <= w_a1; w_d2a <= w_d1;
        w_v2b <= w_v1; w_a2b <= w_a1; w_d2b <= w_d1;
    end

    // ---------------------------------------------------------------- read control
    reg [RDL-1:0] vdl = {RDL{1'b0}};
    always @(posedge clk) vdl <= rst ? {RDL{1'b0}} : {vdl[RDL-2:0], in_valid};
    wire r_ev = vdl[RDL-1];

    // v = (step + 1) mod L: position in the output window of the entry issued now
    wire [KW-1:0] v, ld;
    wire [AW-1:0] nm1, p0, p1;
    wire          f_v0, f_v1, f_v15, f_vl1, bpar, wpar;
    wire [2:0]    wn;
    wire [KW-1:0] v_n  = f_vl1 ? {KW{1'b0}} : v + 1'b1;
    wire [KW-1:0] ld_n = f_vl1 ? LM1 : ld - 1'b1;
    hsv_creg #(.C(C), .W(KW), .INIT(1))   u_v    (.clk(clk), .rst(rst), .en(r_ev), .d(v_n),  .q(v));
    hsv_creg #(.C(C), .W(KW), .INIT(L-2)) u_ld   (.clk(clk), .rst(rst), .en(r_ev), .d(ld_n), .q(ld));
    hsv_creg #(.C(C), .W(1), .INIT(1'b0)) u_fvl1 (.clk(clk), .rst(rst), .en(r_ev), .d(v == LM2), .q(f_vl1));
    hsv_creg #(.C(C), .W(1), .INIT(1'b0)) u_fv0  (.clk(clk), .rst(rst), .en(r_ev), .d(f_vl1), .q(f_v0));
    hsv_creg #(.C(C), .W(1), .INIT(1'b1)) u_fv1  (.clk(clk), .rst(rst), .en(r_ev), .d(f_v0), .q(f_v1));
    hsv_creg #(.C(C), .W(1), .INIT(1'b1)) u_fv15 (.clk(clk), .rst(rst), .en(r_ev), .d(v <= 4 && !f_vl1), .q(f_v15));
    hsv_creg #(.C(C), .W(1), .INIT(1'b0)) u_bpar (.clk(clk), .rst(rst), .en(r_ev), .d(bpar ^ f_v0),  .q(bpar));
    hsv_creg #(.C(C), .W(1), .INIT(1'b0)) u_wpar (.clk(clk), .rst(rst), .en(r_ev), .d(wpar ^ f_vl1), .q(wpar));
    hsv_creg #(.C(C), .W(3), .INIT(3'd0)) u_wn   (.clk(clk), .rst(rst), .en(r_ev),
                                                  .d(wn + {2'b00, f_vl1 & ~wn[2]}), .q(wn));
    hsv_creg #(.C(C), .W(AW), .INIT({AW{1'b1}})) u_nm1 (.clk(clk), .rst(rst), .en(r_ev), .d(nm1 + 1'b1), .q(nm1));

    // unit u starts when the block (parity u) begins: k = 0, v = 1
    wire          st0 = f_v1 & ~bpar;
    wire          st1 = f_v1 &  bpar;
    wire [AW-1:0] ad0 = st0 ? nm1 : p0;
    wire [AW-1:0] ad1 = st1 ? nm1 : p1;
    generate
        if (C == 2) begin : g_p2
            // as below, but with the choice in the first and the subtraction
            // in the second clock of the loop
            reg [AW-1:0] x0 = {AW{1'b0}}, x1 = {AW{1'b0}}, y0 = {AW{1'b0}}, y1 = {AW{1'b0}};
            reg          xd = 1'b0;
            always @(posedge clk) begin
                x0 <= r_ev ? ad0 : p0;
                x1 <= r_ev ? ad1 : p1;
                xd <= r_ev;
                y0 <= x0 - {{(AW-1){1'b0}}, xd};
                y1 <= x1 - {{(AW-1){1'b0}}, xd};
            end
            assign p0 = y0;
            assign p1 = y1;
        end else begin : g_pn
            hsv_creg #(.C(C), .W(AW)) u_p0 (.clk(clk), .rst(rst), .en(r_ev), .d(ad0 - 1'b1), .q(p0));
            hsv_creg #(.C(C), .W(AW)) u_p1 (.clk(clk), .rst(rst), .en(r_ev), .d(ad1 - 1'b1), .q(p1));
        end
    endgenerate

    // per-step flags, for the clock in which the entry stands in front of the
    // first narrowing stage (the loop stage then handles the entry 5 steps older)
    wire zf0_i  = (~bpar & f_v15) | ( bpar & f_v0);   // unit 0: force its decision to 0
    wire zf1_i  = ( bpar & f_v15) | (~bpar & f_v0);
    wire osel_i = f_v0 ? bpar : ~bpar;                // unit whose bit is output

    // address register, RAM (2 clocks), fabric register: 4 clocks
    wire [AWT-1:0] ad0_x = ad0, ad1_x = ad1;
    (* keep = "true" *) reg [AWT-1:0] ra0 = {AWT{1'b0}}, ra1 = {AWT{1'b0}};
    always @(posedge clk) begin
        ra0 <= (ad0_x << CB) | ph_x;
        ra1 <= (ad1_x << CB) | ph_x;
    end
    wire [63:0] rd0, rd1;
    hsv_sdpram #(.AW(AWT), .DW(64), .OREG(1), .STYLE("block"), .RWCOLL("no")) u_ram0
        (.clk(clk), .we(w_v2a), .wa(w_a2a), .wd(w_d2a), .ra(ra0), .rd(rd0));
    hsv_sdpram #(.AW(AWT), .DW(64), .OREG(1), .STYLE("block"), .RWCOLL("no")) u_ram1
        (.clk(clk), .we(w_v2b), .wa(w_a2b), .wd(w_d2b), .ra(ra1), .rd(rd1));
    reg [63:0] e0 = 64'd0, e1 = 64'd0;
    always @(posedge clk) begin e0 <= rd0; e1 <= rd1; end

    // flags travel with the entry
    localparam FD = 4;
    localparam FW = 4 + 1 + KW + KW + PHW + 1;    // zf0 zf1 osel warm wpar v ld ph valid
    reg [FW-1:0] fdl [0:FD];
    wire [FW-1:0] f_in = {zf0_i, zf1_i, osel_i, wn[2], wpar, v, ld, ph, r_ev};
    integer i;
    initial for (i = 0; i <= FD; i = i + 1) fdl[i] = {FW{1'b0}};
    always @(posedge clk) begin
        fdl[0] <= rst ? {FW{1'b0}} : f_in;
        for (i = 1; i <= FD; i = i + 1) fdl[i] <= rst ? {FW{1'b0}} : fdl[i-1];
    end
    wire            e_zf0, e_zf1, e_osel, e_warm, e_wpar, e_v_;
    wire [KW-1:0]   e_v, e_ld;
    wire [PHW-1:0]  e_ph;
    assign {e_zf0, e_zf1, e_osel, e_warm, e_wpar, e_v, e_ld, e_ph, e_v_} = fdl[FD-1];
    wire            o_zf0, o_zf1, o_osel, o_warm, o_wpar, o_v_;
    wire [KW-1:0]   o_v, o_ld;
    wire [PHW-1:0]  o_ph;
    assign {o_zf0, o_zf1, o_osel, o_warm, o_wpar, o_v, o_ld, o_ph, o_v_} = fdl[FD];

    // copies of the step flag for the narrowing stages
    (* keep = "true" *) reg [XREP-1:0] ev0 = {XREP{1'b0}}, ev1 = {XREP{1'b0}};
    always @(posedge clk) begin
        ev0 <= {XREP{~rst & fdl[FD-2][0]}};
        ev1 <= {XREP{~rst & fdl[FD-2][0]}};
    end

    // ---------------------------------------------------------------- traceback units
    wire x0_s0, x1_s0;             // decision just made (first stage of its delay line)
    hsv_tbunit #(.C(C), .XREP(XREP)) u_tb0 (.clk(clk), .ev(ev0), .zf(e_zf0), .e(e0), .x_s0(x0_s0));
    hsv_tbunit #(.C(C), .XREP(XREP)) u_tb1 (.clk(clk), .ev(ev1), .zf(e_zf1), .e(e1), .x_s0(x1_s0));

    // ---------------------------------------------------------------- block reversal
    reg            l_we = 1'b0, l_warm = 1'b0;
    reg            l_wd = 1'b0;
    reg [LAW-1:0]  l_wa = {LAW{1'b0}}, l_ra = {LAW{1'b0}};
    wire           l_rd;
    wire [LAW-1:0] wa_x = { o_wpar, o_v };
    wire [LAW-1:0] ra_x = {~o_wpar, o_ld};
    wire [LAW-1:0] oph_x = (C > 1) ? o_ph : 1'b0;
    wire [LAW-1:0] wa_n = (wa_x << CB) | oph_x;
    wire [LAW-1:0] ra_n = (ra_x << CB) | oph_x;
    always @(posedge clk) begin
        l_we   <= o_v_ & ~rst;
        l_warm <= o_v_ & o_warm & ~rst;
        l_wd   <= o_osel ? x1_s0 : x0_s0;
        l_wa   <= wa_n;
        l_ra   <= ra_n;
    end
    hsv_sdpram #(.AW(LAW), .DW(1), .OREG(1), .STYLE(LIFO_STYLE), .RWCOLL("no")) u_lifo
        (.clk(clk), .we(l_we), .wa(l_wa), .wd(l_wd), .ra(l_ra), .rd(l_rd));

    // out_valid 14 clocks after in_valid (22 after the input of hsv_core, which
    // keeps a stream in its own slot for C = 1, 2, 4)
    reg [3:0] vo = 4'd0;
    reg       ob = 1'b0;
    always @(posedge clk) begin
        vo <= rst ? 4'd0 : {vo[2:0], l_warm};
        ob <= l_rd;
        out_bit   <= ob;
        out_valid <= vo[2] & ~rst;
    end
endmodule

// -----------------------------------------------------------------------------
// One traceback unit: the look-ahead recursion. ev[.] are copies of the step
// flag, e the survivor entry that enters the first stage in this clock, zf
// forces the decision to 0 (around the start of a new traceback: state 0).
// -----------------------------------------------------------------------------
module hsv_tbunit #(
    parameter C    = 2,
    parameter XREP = 4
) (
    input  wire            clk,
    input  wire [XREP-1:0] ev,
    input  wire            zf,
    input  wire [63:0]     e,
    output wire            x_s0
);
    // newest decision of the stream in this clock, XREP copies
    (* keep = "true" *) reg [XREP-1:0] xr = {XREP{1'b0}};

    wire [31:0] q5;
    wire [15:0] q4;
    wire [7:0]  q3;
    wire [3:0]  q2;
    wire [1:0]  q1;
    wire [31:0] n5;
    wire [15:0] n4;
    wire [7:0]  n3;
    wire [3:0]  n2;
    wire [1:0]  n1;
    genvar g;
    generate
        for (g = 0; g < 32; g = g + 1) begin : g5
            assign n5[g] = xr[1 + g / 16] ? e[2*g+1] : e[2*g];
        end
        for (g = 0; g < 16; g = g + 1) begin : g4
            assign n4[g] = xr[3] ? q5[2*g+1] : q5[2*g];
        end
        for (g = 0; g < 8; g = g + 1) begin : g3
            assign n3[g] = xr[0] ? q4[2*g+1] : q4[2*g];
        end
        for (g = 0; g < 4; g = g + 1) begin : g2
            assign n2[g] = xr[0] ? q3[2*g+1] : q3[2*g];
        end
        for (g = 0; g < 2; g = g + 1) begin : g1
            assign n1[g] = xr[0] ? q2[2*g+1] : q2[2*g];
        end
    endgenerate
    hsv_creg #(.C(C), .W(16), .RST(0)) u_q5a (.clk(clk), .rst(1'b0), .en(ev[1]), .d(n5[15:0]),  .q(q5[15:0]));
    hsv_creg #(.C(C), .W(16), .RST(0)) u_q5b (.clk(clk), .rst(1'b0), .en(ev[2]), .d(n5[31:16]), .q(q5[31:16]));
    hsv_creg #(.C(C), .W(16), .RST(0)) u_q4  (.clk(clk), .rst(1'b0), .en(ev[3]), .d(n4), .q(q4));
    hsv_creg #(.C(C), .W(8),  .RST(0)) u_q3  (.clk(clk), .rst(1'b0), .en(ev[0]), .d(n3), .q(q3));
    hsv_creg #(.C(C), .W(4),  .RST(0)) u_q2  (.clk(clk), .rst(1'b0), .en(ev[0]), .d(n2), .q(q2));
    hsv_creg #(.C(C), .W(2),  .RST(0)) u_q1  (.clk(clk), .rst(1'b0), .en(ev[0]), .d(n1), .q(q1));

    wire x_new = ev[0] ? (zf ? 1'b0 : (xr[0] ? q1[1] : q1[0])) : xr[0];
    integer i;
    generate
        if (C == 1) begin : g_c1
            always @(posedge clk) xr <= {XREP{x_new}};
            assign x_s0 = xr[0];
        end else begin : g_cn
            reg [C-2:0] xs = {(C-1){1'b0}};
            always @(posedge clk) begin
                xs[0] <= x_new;
                for (i = 1; i < C - 1; i = i + 1) xs[i] <= xs[i-1];
                xr <= {XREP{xs[C-2]}};
            end
            assign x_s0 = xs[0];
        end
    endgenerate
endmodule

`default_nettype wire
