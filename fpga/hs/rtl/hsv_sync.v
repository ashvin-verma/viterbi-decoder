// =============================================================================
// hsv_sync.v -- in front of and around the decoder core: depuncturing and
// node synchronisation. Both carry C interleaved streams like the core
// (clock n belongs to stream n mod C; see hsv_creg), C = 1 or 2, and keep a
// stream in its slot (latencies are even).
//
//   hsv_depunc    serial channel symbols -> trellis steps, CCSDS punctured
//                 rates, symbol slip
//   hsv_nodesync  re-encodes the decoded bits, compares them with the
//                 received hard decisions: channel symbol error rate monitor
//                 and automatic symbol slip
// =============================================================================
`default_nettype none

// -----------------------------------------------------------------------------
// hsv_depunc
//
// in_sym = {hard, mag[2:0]}, one channel symbol per in_valid, in the order
// transmitted (CCSDS 131.0-B table 3-1: per bit time C1 then C2, punctured
// symbols left out). Output: one trellis step (two soft code bits, mag 0 for a
// punctured one) when its symbols are in. inv_c2 undoes the CCSDS inversion
// of C2 (rate 1/2).
//
// slip (a pulse in the stream's slot) makes the stream drop its next channel
// symbol: that walks through all alignments of the symbol stream against the
// puncture pattern (2 at rate 1/2, 3, 4, 6, 8 at 2/3 .. 7/8).
// out_valid is 2 clocks behind the in_valid that completed the step.
// -----------------------------------------------------------------------------
module hsv_depunc #(
    parameter C = 2
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [2:0] rate,
    input  wire       inv_c2,
    input  wire       in_valid,
    input  wire [3:0] in_sym,
    input  wire       slip,
    output reg        out_valid = 1'b0,
    output reg  [3:0] out_s0 = 4'd0,
    output reg  [3:0] out_s1 = 4'd0
);
    function [4:0] punc;           // {last phase, keep C1, keep C2}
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

    wire [2:0] ph;
    wire       have, spend;
    wire [3:0] sfirst;
    wire [2:0] plast;
    wire [1:0] keep;
    assign {plast, keep} = punc(rate, ph);

    wire drop    = in_valid & spend;
    wire take    = in_valid & ~spend;
    wire pair    = (keep == 2'b11);
    wire store   = take & pair & ~have;             // first symbol of a pair
    wire emit    = take & ~(pair & ~have);
    wire [2:0] ph_n = (ph == plast) ? 3'd0 : ph + 3'd1;

    hsv_creg #(.C(C), .W(3)) u_ph    (.clk(clk), .rst(rst), .en(emit), .d(ph_n), .q(ph));
    hsv_creg #(.C(C), .W(1)) u_have  (.clk(clk), .rst(rst), .en(take), .d(store), .q(have));
    hsv_creg #(.C(C), .W(1)) u_spend (.clk(clk), .rst(rst), .en(slip | drop), .d(slip), .q(spend));
    hsv_creg #(.C(C), .W(4), .RST(0)) u_first (.clk(clk), .rst(1'b0), .en(store), .d(in_sym), .q(sfirst));

    wire [3:0] c2  = {in_sym[3] ^ inv_c2, in_sym[2:0]};
    wire [3:0] e_s0 = pair ? sfirst : (keep[1] ? in_sym : 4'd0);
    wire [3:0] e_s1 = (pair | keep[0]) ? c2 : 4'd0;
    reg        v1 = 1'b0;
    reg [3:0]  a1 = 4'd0, b1 = 4'd0;
    always @(posedge clk) begin
        v1 <= emit & ~rst; a1 <= e_s0; b1 <= e_s1;
        out_valid <= v1 & ~rst; out_s0 <= a1; out_s1 <= b1;
    end
endmodule

// -----------------------------------------------------------------------------
// hsv_nodesync
//
// Keeps the hard decisions of every step given to the decoder ({hard, not
// erased} per code bit, in a block RAM), re-encodes the decoded bits and
// counts, over windows of 2^WL compared code bits (4096), how many differ: mis.
//
// In node sync mis/4096 is the channel symbol error rate (plus what the
// decoder got wrong). Out of sync the decoder still finds the codeword
// nearest to what it is given, so the count is far from half, and less the
// weaker the code: thresh must be set for the rate and the lowest
// signal-to-noise ratio expected. Measured in simulation (sim/tb_hsv_sync.v,
// 15-level quantiser at 3.0 steps amplitude, erased symbols are not counted;
// range over the windows and over all wrong alignments):
//
//     rate  Eb/N0   in sync    out of sync   thresh used in the tests
//     1/2   2.0 dB  295..338   550..582      450
//     1/2   6.0 dB   35..52    539..571
//     2/3   3.0 dB   95..135   333..346      235
//     3/4   3.5 dB   71..75    239..266      160
//     5/6   4.0 dB   30..31    165..189      100
//     7/8   4.5 dB   27        112..168       70
//     7/8   8.0 dB    0        147..154
//
// Per window and stream: st_valid (one clock, in the stream's slot) with
// st_mis and st_bad = (mis >= thresh). With auto high a bad window also
// gives slip for hsv_depunc, and the window after a slip is not judged (the
// decoder is still full of the old alignment).
//
// Connect in_* to the decoder's input and dec_* to its output (the k-th
// decoded bit of a stream belongs to its k-th step). The memory holds 2^AW
// steps per stream and must cover the decoder's delay, 4L - 1 steps plus the
// 22 clocks of the core: 2^AW >= 4L + 28 (AW = 10 for L = 124). C = 1 or 2.
// -----------------------------------------------------------------------------
module hsv_nodesync #(
    parameter C  = 2,
    parameter AW = 10,
    parameter WL = 12
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        auto,
    input  wire [WL:0] thresh,
    input  wire        in_valid,
    input  wire [3:0]  in_s0,
    input  wire [3:0]  in_s1,
    input  wire        dec_valid,
    input  wire        dec_bit,
    output reg         slip = 1'b0,
    output reg         st_valid = 1'b0,
    output reg         st_bad = 1'b0,
    output reg  [WL:0] st_mis = {(WL+1){1'b0}}
);
    localparam CB  = (C > 1) ? $clog2(C) : 0;
    localparam PHW = (CB > 0) ? CB : 1;
    localparam AWT = AW + CB;

    reg [PHW-1:0] ph = {PHW{1'b0}};
    always @(posedge clk) begin
        if (rst || C == 1 || ph == C - 1) ph <= {PHW{1'b0}};
        else                              ph <= ph + 1'b1;
    end
    wire [AWT-1:0] ph_x = (C > 1) ? ph : 1'b0;

    // ---- received hard decisions, one entry per step
    wire [AW-1:0]  wcnt, rcnt;
    hsv_creg #(.C(C), .W(AW)) u_wcnt (.clk(clk), .rst(rst), .en(in_valid),  .d(wcnt + 1'b1), .q(wcnt));
    hsv_creg #(.C(C), .W(AW)) u_rcnt (.clk(clk), .rst(rst), .en(dec_valid), .d(rcnt + 1'b1), .q(rcnt));
    wire [AWT-1:0] wcnt_x = wcnt, rcnt_x = rcnt;
    // written two clocks after in_valid: the first register is one the
    // decoder has as well, the second stands at the block RAM
    reg            w_v0 = 1'b0;
    reg [AWT-1:0]  w_a0 = {AWT{1'b0}}, r_a = {AWT{1'b0}};
    reg [3:0]      w_d0 = 4'd0;
    (* keep = "true", shreg_extract = "no" *) reg           w_v = 1'b0;
    (* keep = "true", shreg_extract = "no" *) reg [AWT-1:0] w_a = {AWT{1'b0}};
    (* keep = "true", shreg_extract = "no" *) reg [3:0]     w_d = 4'd0;
    wire [3:0]     r_d;            // {hard0, kept0, hard1, kept1}
    always @(posedge clk) begin
        w_v0 <= in_valid & ~rst;
        w_a0 <= (wcnt_x << CB) | ph_x;
        w_d0 <= {in_s0[3], |in_s0[2:0], in_s1[3], |in_s1[2:0]};
        w_v <= w_v0; w_a <= w_a0; w_d <= w_d0;
        r_a <= (rcnt_x << CB) | ph_x;
    end
    hsv_sdpram #(.AW(AWT), .DW(4), .OREG(1), .STYLE("block"), .RWCOLL("no")) u_ram
        (.clk(clk), .we(w_v), .wa(w_a), .wd(w_d), .ra(r_a), .rd(r_d));

    // decoded bit alongside the RAM read (3 clocks), one more to make it 4
    reg [3:0] dv = 4'd0, db = 4'd0;
    reg [3:0] rq = 4'd0;
    always @(posedge clk) begin
        dv <= rst ? 4'd0 : {dv[2:0], dec_valid};
        db <= {db[2:0], dec_bit};
        rq <= r_d;
    end
    wire ev = dv[3];
    wire eb = db[3];

    // ---- re-encode and compare
    wire [5:0] est;
    wire [6:0] ereg = {est, eb};
    hsv_creg #(.C(C), .W(6)) u_est (.clk(clk), .rst(rst), .en(ev), .d(ereg[5:0]), .q(est));
    wire c0 = ^(ereg & 7'o117);
    wire c1 = ^(ereg & 7'o155);
    reg       m_v = 1'b0;
    reg [1:0] m_cmp = 2'd0, m_mis = 2'd0;
    always @(posedge clk) begin
        m_v   <= ev & ~rst;
        m_cmp <= {1'b0, rq[2]} + {1'b0, rq[0]};
        m_mis <= {1'b0, rq[2] & (rq[3] ^ c0)} + {1'b0, rq[0] & (rq[1] ^ c1)};
    end

    // ---- windows of 2^WL compared code bits
    wire [WL:0] acc_c, acc_m;
    wire        hold;                       // window after a slip: not judged
    wire        full = acc_c[WL];
    wire [WL:0] cmp_x = m_cmp, mis_x = m_mis;
    hsv_creg #(.C(C), .W(WL+1)) u_accc (.clk(clk), .rst(rst), .en(m_v),
        .d(full ? cmp_x : acc_c + cmp_x), .q(acc_c));
    hsv_creg #(.C(C), .W(WL+1)) u_accm (.clk(clk), .rst(rst), .en(m_v),
        .d(full ? mis_x : acc_m + mis_x), .q(acc_m));
    // end of a window: two more clocks for the comparison with thresh
    reg        w1 = 1'b0, w2 = 1'b0, bad2 = 1'b0;
    reg [WL:0] mis1 = {(WL+1){1'b0}}, mis2 = {(WL+1){1'b0}};
    always @(posedge clk) begin
        w1 <= m_v & full & ~rst; mis1 <= acc_m;
        w2 <= w1 & ~rst;         mis2 <= mis1; bad2 <= (mis1 >= thresh);
    end
    hsv_creg #(.C(C), .W(1)) u_hold (.clk(clk), .rst(rst), .en(w2),
        .d(bad2 & auto & ~hold), .q(hold));
    always @(posedge clk) begin
        st_valid <= w2 & ~rst;
        st_bad   <= bad2 & ~hold;
        st_mis   <= mis2;
        slip     <= w2 & bad2 & auto & ~hold & ~rst;
    end
endmodule

`default_nettype wire
