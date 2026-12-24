`default_nettype none

// Survivor unit of the in-place decoder core (viterbi_core_ip): the survivor
// rows, the row pointer, the traceback and the warm-up, as one block with the
// core's COMMIT timing.
//
//   decision depth  D = ROWS + M - 2 * (NDEC - 1)
//
// for any ROWS >= M + NDEC. The rows need not be a multiple of M: the row
// number is then a counter of its own. If they are, the rows are numbered
// {q, p} with p the core's rotation counter, as in surv_mem, which saves the
// low digit's flops and decoders (6 flops at K = 7).
//
// Addresses and decisions are the core's (see viterbi_core_ip, pm_mem,
// acs_bfly): a state lives at its address rotated by the symbol number, a
// butterfly is the bank 0 word n at address {^n, n} and the bank 1 word at
// the same address with bit f = M-1-p flipped, and a decision bit says "this
// state came from the other word of its butterfly". One traceback step is
//     address ^= decision << f,   p -= 1,   row -= 1
// and the decision read from the oldest row puts the decoded bit at address
// bit f.
//
// NDEC = 1. Every symbol starts a burst that reads all ROWS rows, newest
// first, one a clock, and gives one bit. The burst must be over before the
// next COMMIT: ROWS <= clocks per symbol - 1 (33 at K = 7).
//
// NDEC = n > 1. Every n-th symbol starts a burst, which gives n bits (the n
// oldest rows it reads), so it may take n symbol periods:
// ROWS - n + 1 <= n * clocks per symbol - 1 (ROWS <= 68 at K = 7, n = 2).
// The n - 1 rows that are overwritten while it runs are not read, and the
// newest of the n bits has n - 1 rows less behind it: that is the 2 (n - 1)
// in D. The n bits leave oldest first on n clocks in a row.
//
// PACK = 0. A row is the S decisions in address order (dec_row, from pm_mem).
//
// PACK = 1. A row is 10 x 5 + 4 + 4 = 58 bits at K = 7 instead of 64.
// PACK = 2. The same with 2 bits in place of the last 4: 56 bits. Needs the
// compare-select with the tie rule of acs_bfly TIE0 = 1 (see below).
// The two compare-selects of a butterfly see the same two metrics and the
// same two branch costs:
//     dec0 = (pm1 - pm0 < lim),   dec1 = (pm0 - pm1 < lim),   lim = bm_e - bm_n
// so of the four pairs (dec0, dec1) one never occurs: lim > 0 excludes
// (0,0), lim <= 0 excludes (1,1). A butterfly is therefore one of three:
//     0   both states came from the bank 0 word   (dec0, dec1) = (0, 1)
//     1   both came from the bank 1 word                         (1, 0)
//     2   "split": each kept its own word (0,0) or each took the other (1,1)
// and which split it was depends only on the sign of lim, i.e. on the
// received symbol and on the expected symbol of the butterfly's own branches
// ("label", 2 bits). Three butterflies go into 5 bits (27 of 32 codes), the
// last S/2 mod 3 butterflies stay as 2 bits each, and 4 bits per row say for
// each label which split its butterflies made. Nothing about the tie rule of
// the compares is assumed beyond the three lines above: the split kind of a
// label is taken from a split that happened, not computed.
//
// A label and its complement have opposite lim. If the compares are
//     dec0 = (pm1 - pm0 < lim),   dec1 = (pm0 - pm1 <= lim)
// (the bank 0 word wins every tie; acs_bfly TIE0 = 1), there is no split at
// lim = 0 either, so the splits of a label and of its complement are always
// of opposite kinds and one bit for the two is enough: PACK = 2.
//
// The packed row is collected in latch words of its own (5 bits every third
// butterfly, on a write pulse and a group select that obey vit_tech.v's
// rule), so the core's metric words need no decision bit (pm_mem DEC = 0).
//
// Timing, in the core's cycles:
//   butterfly n is read in a SWEEP cycle (run, lab) and written in the next
//   (dec0, dec1 from flops); DRAIN writes the last one; in COMMIT the row is
//   written into the array (wr_en = drain) and the traceback is loaded.
//   NDEC = 1: the decoded bit comes ROWS + 1 clocks after COMMIT.
//   NDEC = n: the n bits come ROWS - n + 2 ... ROWS + 1 clocks after the
//   COMMIT that started the burst.
//   `busy` is high during the burst.
module surv_unit #(
    parameter int M      = 6,
    parameter int ROWS   = 24,
    parameter int NDEC   = 1,
    parameter int PACK   = 0,           // 0: plain rows, 1: packed, 2: packed, 2 split bits
    parameter int G0_OCT = 'o117,       // only for PACK: labels at the read
    parameter int G1_OCT = 'o155,
    parameter int S      = 1 << M,
    parameter int PW     = $clog2(M),
    parameter int RW     = (ROWS > 1) ? $clog2(ROWS) : 1
) (
    input  wire          clk,
    input  wire          rst,

    // PACK = 0: all decisions of the symbol, in address order, stable in COMMIT
    input  wire [S-1:0]  dec_row,
    // PACK = 1: butterfly by butterfly
    input  wire          run,           // a butterfly is read in this cycle
    input  wire [1:0]    lab,           // expected symbol {c0, c1} on its own branches
    input  wire          dec0,          // decisions of the butterfly read one cycle ago
    input  wire          dec1,

    input  wire          drain,         // the cycle before COMMIT
    input  wire          commit,
    input  wire [PW-1:0] p,             // rotation of the symbol being committed
    input  wire [M-1:0]  best_a,        // address of its best state
    input  wire          force_state0,

    output wire          busy,
    output wire          dec_bit_valid,
    output wire          dec_bit
);
  localparam int AW  = M - 1;                    // butterfly number
  localparam int NB  = 1 << AW;                  // butterflies
  localparam int NG  = NB / 3;                   // groups of three
  localparam int REM = NB % 3;                   // butterflies left over (1 or 2)
  localparam int GW  = (NG > 1) ? $clog2(NG + 1) : 1;
  localparam int SB  = (PACK == 2) ? 2 : 4;      // split bits in a packed row
  localparam int W   = (PACK != 0) ? (5*NG + 2*REM + SB) : S;
  localparam int LEN = ROWS - NDEC + 1;          // rows read by a burst
  localparam int T0  = ROWS + M - NDEC;          // symbol of the first burst
  localparam int KW  = (NDEC > 1) ? $clog2(NDEC) : 1;
  // row number = hi * NL + lo
  localparam bit DIG = (ROWS % M == 0);          // lo is the rotation
  localparam int NL  = DIG ? M : 8;
  localparam int LW  = $clog2(NL);
  localparam int NH  = (ROWS + NL - 1) / NL;
  localparam int HW  = (NH > 1) ? $clog2(NH) : 1;
  localparam int R0  = T0 % ROWS;                // row of the first burst

  generate
    if (NDEC < 1 || ROWS < M + NDEC) begin : g_bad
      initial $fatal(1, "surv_unit: ROWS must be at least M + NDEC");
    end
  endgenerate

  // ---- row pointers ----
  // w: the row written in COMMIT, moves on at its end. t: the row the
  // traceback reads. A value that is no row (after an upset) is left by the
  // next step.
  wire              load;
  reg  [PW-1:0]     tb_p;
  wire [LW-1:0]     w_lo, t_lo;
  wire [HW-1:0]     w_hi, t_hi;
  wire              r_last;                      // w is the last row
  wire              r_first;                     // w is the row of the first burst
  wire              t_at_w;                      // t = w
  generate
    if (DIG) begin : g_dig
      reg  [HW-1:0] q, tb_q;
      wire          p_last = (p >= PW'(M - 1));
      wire          q_last = (q >= HW'(NH - 1));
      always_ff @(posedge clk or posedge rst) begin
        if (rst)                  q <= '0;
        else if (commit & p_last) q <= q_last ? '0 : q + 1'b1;
      end
      always_ff @(posedge clk) begin
        if (load)              tb_q <= q;
        else if (tb_p == '0)   tb_q <= (tb_q == '0) ? HW'(NH - 1) : tb_q - 1'b1;
      end
      assign w_lo    = p;
      assign w_hi    = q;
      assign t_lo    = tb_p;
      assign t_hi    = tb_q;
      assign r_last  = p_last & q_last;
      assign r_first = (p == PW'(R0 % M)) & (q == HW'(R0 / M));
      assign t_at_w  = (tb_p == p) & (tb_q == q);
    end else begin : g_bin
      reg  [RW-1:0] r, tb_r;
      assign r_last = (r >= RW'(ROWS - 1));
      always_ff @(posedge clk or posedge rst) begin
        if (rst)         r <= '0;
        else if (commit) r <= r_last ? '0 : r + 1'b1;
      end
      always_ff @(posedge clk) begin
        if (load) tb_r <= r;
        else      tb_r <= (tb_r == '0) ? RW'(ROWS - 1) : tb_r - 1'b1;
      end
      assign w_lo = r[LW-1:0];
      assign t_lo = tb_r[LW-1:0];
      if (RW > LW) begin : g_hi
        assign w_hi = r[RW-1:LW];
        assign t_hi = tb_r[RW-1:LW];
      end else begin : g_nohi
        assign w_hi = '0;
        assign t_hi = '0;
      end
      assign r_first = (r == RW'(R0));
      assign t_at_w  = (tb_r == r);
    end
  endgenerate

  // ---- which symbols start a burst ----
  generate
    if (NDEC > 1) begin : g_phase
      reg [KW-1:0] k;
      always_ff @(posedge clk or posedge rst) begin
        if (rst)         k <= '0;
        else if (commit) k <= (k >= KW'(NDEC - 1)) ? '0 : k + 1'b1;
      end
      assign load = commit & (k == KW'(T0 % NDEC));
    end else begin : g_every
      assign load = commit;
    end
  endgenerate

  // ---- warm-up: the first burst is the one of symbol T0 ----
  // (the first that reads only rows written since reset and whose oldest bit
  // is information bit 0)
  reg  wrapped, warm;
  wire warm_hit = (T0 >= ROWS) ? (wrapped & r_first) : r_first;
  wire warm_nx  = warm | warm_hit;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      wrapped <= 1'b0; warm <= 1'b0;
    end else if (commit) begin
      if (r_last) wrapped <= 1'b1;
      warm <= warm_nx;
    end
  end

  // ---- the row to write ----
  wire [W-1:0] row_w;
  generate
    if (PACK != 0) begin : g_pack
      // Butterfly as a trit {split, value}: 00, 01, 10.
      wire       split = ~(dec0 ^ dec1);
      wire [1:0] trit  = {split, ~split & dec0};

      reg        run_q, en_q;
      reg  [1:0] lab_q, c3, tq1, tq2;
      reg  [SB-1:0] st;
      // which split bit a label uses, and whether it is kept inverted
      wire       st_i = (PACK == 2) ? (lab_q[1] ^ lab_q[0]) : 1'b0;
      wire       st_x = (PACK == 2) ? lab_q[1] : 1'b0;
      reg  [GW-1:0] gcnt;
      // write pulse of a group: in the write cycle of its third butterfly
      wire       en = run & (c3 == 2'd2);
      always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
          run_q <= 1'b0; en_q <= 1'b0; c3 <= 2'd0; gcnt <= '0;
        end else begin
          run_q <= run;
          en_q  <= en;
          c3    <= (!run || c3 == 2'd2) ? 2'd0 : c3 + 2'd1;
          // moves on the edge that ends a group's write cycle; back to 0 for
          // the next symbol
          if (commit)    gcnt <= '0;
          else if (en_q) gcnt <= gcnt + 1'b1;
        end
      end
      always_ff @(posedge clk) begin
        lab_q <= lab;
        if (run_q) begin
          tq1 <= trit;
          tq2 <= tq1;
          // 1: each took the other word
          if (split) begin
            if (PACK == 2) st[st_i]  <= dec0 ^ st_x;
            else           st[lab_q] <= dec0;
          end
        end
      end

      // Three trits in five bits. t0 is the first butterfly of the group.
      //   t1, t0 both split : 11 0 t2
      //   else              : t2 (never 11), then t1 = split ? {t0[0], 11}
      //                                                      : {t1[0], t0}
      wire [1:0] t0 = tq2, t1 = tq1, t2 = trit;
      wire [4:0] code = (t1[1] & t0[1]) ? {2'b11, 1'b0, t2}
                      : {t2, t1[1] ? {t0[0], 2'b11} : {t1[0], t0}};

      wire gpulse;
      vit_pulse u_gp (.clk(clk), .en(en), .pulse(gpulse));
      wire [5*NG-1:0] grp;
      genvar g;
      for (g = 0; g < NG; g = g + 1) begin : g_grp
        vit_word #(.W(5), .STRONG(5'b11111)) u_w (
          .clk(clk), .pulse(gpulse), .sel(gcnt == GW'(g)), .d(code), .q(grp[5*g +: 5])
        );
      end
      // The left-over butterflies are the last ones: they are still in the
      // trit flops when the row is written, and until the next symbol's first
      // write cycle.
      wire [W-5*NG-1:0] rest;
      if (REM == 2) begin : g_r2
        assign rest = {st, tq1, tq2};
      end else begin : g_r1
        assign rest = {st, tq1};
      end
      for (g = 0; g < W - 5*NG; g = g + 1) begin : g_rest     // flops of drive 1, loads in every row
        vit_buf #(.DRIVE(4)) u_b (.a(rest[g]), .z(row_w[5*NG + g]));
      end
      assign row_w[5*NG-1:0] = grp;
      wire _unused = &{dec_row, 1'b0};
    end else begin : g_plain
      assign row_w = dec_row;
      wire _unused = &{run, lab, dec0, dec1, 1'b0};
    end
  endgenerate

  // ---- rows ----
  wire [W-1:0]  row_r;
  surv_array #(.ROWS(ROWS), .W(W), .NL(NL)) u_rows (
    .clk(clk), .wr_en(drain), .wr_lo(w_lo), .wr_hi(w_hi), .d(row_w),
    .rd_lo(t_lo), .rd_hi(t_hi), .q(row_r)
  );

  // ---- traceback ----
  reg           tb_busy;
  reg  [M-1:0]  tb_a;
  reg           force_q;
  wire [M-1:0]  tb_poh = M'(1) << tb_p;
  wire [M-1:0]  tb_flip;
  genvar gb, gf;
  generate
    for (gb = 0; gb < M; gb = gb + 1) begin : g_tbflip
      assign tb_flip[gb] = tb_poh[M-1-gb];
    end
  endgenerate

  wire tb_bit;
  generate
    if (PACK != 0) begin : g_unpack
      localparam logic [M:0] G0 = (M+1)'(G0_OCT);
      localparam logic [M:0] G1 = (M+1)'(G1_OCT);
      // label of the butterfly of address tb_a in a row of rotation tb_p (the
      // masks are the core's: address bit b holds state bit (b + p) mod M)
      wire [M-1:0] m0, m1;
      for (gb = 0; gb < M; gb = gb + 1) begin : g_mask
        wire [M-1:0] s0, s1;
        for (gf = 0; gf < M; gf = gf + 1) begin : g_rot
          localparam int KB = (gb + gf) % M;
          assign s0[gf] = tb_poh[gf] & (KB != M-1) & G0[KB + 1];
          assign s1[gf] = tb_poh[gf] & (KB != M-1) & G1[KB + 1];
        end
        assign m0[gb] = |s0;
        assign m1[gb] = |s1;
      end
      wire [1:0]    lab_r = {^(tb_a & m0), ^(tb_a & m1)};
      // its butterfly: the bank 0 word's number
      wire          bank  = ^tb_a;
      wire [M-1:0]  a0    = tb_a ^ (tb_flip & {M{bank}});
      wire [AW-1:0] n     = a0[AW-1:0];

      // group and place of butterfly n
      wire [NG-1:0] gsel;
      wire [2:0]    psel;
      wire [5*NG-1:0] gbits;
      genvar g, k;
      for (g = 0; g < NG; g = g + 1) begin : g_gs
        assign gsel[g] = (n == AW'(3*g)) | (n == AW'(3*g + 1)) | (n == AW'(3*g + 2));
        assign gbits[5*g +: 5] = row_r[5*g +: 5] & {5{gsel[g]}};
      end
      for (k = 0; k < 3; k = k + 1) begin : g_ps
        wire [NG-1:0] hit;
        for (g = 0; g < NG; g = g + 1) begin : g_h
          assign hit[g] = (n == AW'(3*g + k));
        end
        assign psel[k] = |hit;
      end
      reg [4:0] code;
      integer i;
      always @* begin
        code = 5'd0;
        for (i = 0; i < NG; i = i + 1) code = code | gbits[5*i +: 5];
      end
      wire       esc = code[4] & code[3];
      wire       l3  = code[1] & code[0];
      wire [1:0] u2  = esc ? code[1:0] : code[4:3];
      wire [1:0] u1  = (esc | l3) ? 2'b10 : {1'b0, code[2]};
      wire [1:0] u0  = esc ? 2'b10 : (l3 ? {1'b0, code[2]} : code[1:0]);
      wire [1:0] tg  = ({2{psel[0]}} & u0) | ({2{psel[1]}} & u1) | ({2{psel[2]}} & u2);
      // left-over butterflies, raw
      wire [1:0] tr;
      if (REM == 2) begin : g_r2
        assign tr = (n == AW'(3*NG)) ? row_r[5*NG +: 2] : row_r[5*NG + 2 +: 2];
      end else begin : g_r1
        assign tr = row_r[5*NG +: 2];
      end
      wire [1:0] t   = (n >= AW'(3*NG)) ? tr : tg;
      wire [SB-1:0] stq = row_r[W-1 -: SB];
      wire       kind = (PACK == 2) ? (stq[lab_r[1] ^ lab_r[0]] ^ lab_r[1]) : stq[lab_r];
      assign tb_bit = t[1] ? kind : (t[0] ^ bank);
    end else begin : g_bit
      assign tb_bit = row_r[tb_a];
    end
  endgenerate

  wire [M-1:0] tb_nx  = tb_a ^ (tb_flip & {M{tb_bit}});
  wire         tb_out = |(tb_nx & tb_flip);  // decoded bit, if this row is old enough
  wire         tb_end;

  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      tb_busy <= 1'b0; force_q <= 1'b0;
    end else begin
      force_q <= force_state0;
      if (load) tb_busy <= warm_nx;
      else      tb_busy <= tb_busy & ~tb_end;
    end
  end
  always_ff @(posedge clk) begin
    if (load) begin
      tb_a <= (force_state0 | force_q) ? '0 : best_a;
      tb_p <= p;
    end else begin                         // runs on idly after the burst
      tb_a <= tb_nx;
      tb_p <= (tb_p == '0) ? PW'(M - 1) : tb_p - 1'b1;
    end
  end

  generate
    if (NDEC > 1) begin : g_multi
      // rows still to read after this one; the last NDEC of them give bits
      reg  [RW-1:0]   left;
      reg  [NDEC-1:0] sh, ov;
      assign tb_end = (left == '0);
      wire take = tb_busy & (left < RW'(NDEC));
      always_ff @(posedge clk or posedge rst) begin
        if (rst) ov <= '0;
        else     ov <= (tb_busy & tb_end & ~load) ? '1 : (ov >> 1);
      end
      always_ff @(posedge clk) begin
        if (load)              left <= RW'(LEN - 1);
        else if (left != '0)   left <= left - 1'b1;
        // newest first in, oldest first out
        if (take)              sh <= {sh[NDEC-2:0], tb_out};
        else if (ov[0])        sh <= sh >> 1;
      end
      assign dec_bit_valid = ov[0];
      assign dec_bit       = sh[0];
    end else begin : g_single
      reg out_v, out_b;
      assign tb_end = t_at_w;              // w has moved on: this is the oldest row
      always_ff @(posedge clk or posedge rst) begin
        if (rst) out_v <= 1'b0;
        else     out_v <= tb_busy & tb_end & ~load;
      end
      always_ff @(posedge clk) begin
        if (tb_busy & tb_end) out_b <= tb_out;
      end
      assign dec_bit_valid = out_v;
      assign dec_bit       = out_b;
    end
  endgenerate

  assign busy = tb_busy;
endmodule

`default_nettype wire
