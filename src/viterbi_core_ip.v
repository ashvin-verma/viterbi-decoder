`default_nettype none

// Soft-decision Viterbi decoder core, in-place metrics, one radix-2 butterfly
// per clock. Rate 1/2, any K >= 5 whose two generators both tap the newest and
// the oldest bit (171/133, 23/35, 561/753 all do).
//
// One symbol takes S/2 + 2 clocks (34 at K=7):
//   SWEEP  S/2 clocks: butterfly n = cnt is read and added-compared-selected.
//   DRAIN  1 clock: the last butterfly's results are written.
//   COMMIT 1 clock: the survivor row is written, the traceback of this symbol
//          is loaded, and the next symbol can be taken (ready).
// The traceback reads ROWS rows during the next symbol's sweep. So the decoded
// bit of a symbol comes S/2 + 2 + ROWS clocks after the symbol was taken.
// The survivor rows, the traceback and the warm-up are surv_unit: see there
// for ROWS, NDEC (bits per traceback, for more rows than a symbol has clocks)
// and PACK (58 or 56-bit rows at K = 7).
//
// Addresses. State s after symbol t lives at address rotr(s, t mod M), for the
// metrics and for the decisions alike. With r = t mod M the oldest bit of the
// state before symbol t is address bit f = M-1-r, and so is the newest bit of
// the state after it: the pair of a butterfly is an address and the same with
// bit f flipped, and going back one symbol in the traceback flips bit f or
// leaves it. No rotator anywhere; the generators' masks move instead.
//
// Input symbol: hard bits rx_sym = {c0, c1} plus a 2-bit doubt for each bit,
// 0 = sure ... 3 = erased. An expected bit that disagrees costs MAG - doubt.
// With the doubts tied to 0 this is a hard-decision decoder; erasures are what
// a depuncturer puts in.
//
// Metric width. Rerouting the best path into any state costs at most MAG for
// each code bit in which the two paths differ, and for a linear code the
// worst state needs SPREAD of them: the largest over all states of the least
// weight of a path from state 0 (8 at K=7, 5 at K=5, 10 at K=9). What is stored
// is the metric less the minimum one symbol before; for these codes it still
// is at most SPREAD * MAG once the reset vector has died out (2*M symbols), and
// with INIT = 2^(W-1) nothing wraps before that either.
//
// PMW > 0 makes the metrics PMW bits wide, saturating at 2^PMW - 1:
//   K=7, hard decisions, PMW = 3: every output bit is the same as without
//     saturation, for any input: a state whose metric is above 7 * MAG cannot
//     win any more. (A traceback forced to state 0 when state 0 cannot win any
//     more is the one exception.) INIT must not be above 4 * MAG for this.
//   K=7, soft, PMW = 4 (saturates at 15): the same holds if no doubt is ever 0
//     (magnitudes of at most 2), and on punctured input (at most 15 is reached).
//     Otherwise it is not exact, but no output bit can differ before the sent
//     code word itself has cost 15 (five full-strength bit errors) in one error
//     event. So hard decisions are better given with a doubt of 1 than of 0.
module viterbi_core_ip #(
    parameter int K      = 7,
    parameter int Q      = 4,            // survivor rows = Q * (K-1), unless ROWS is given
    parameter int ROWS   = Q * (K-1),    // decision depth = ROWS + K-1 - 2*(NDEC-1)
    parameter int NDEC   = 1,            // bits decoded per traceback
    parameter int PACK   = 0,            // packed survivor rows: 1 = 58, 2 = 56 bits at K = 7
    parameter int G0_OCT = 'o117,        // bit i taps the input i symbols ago
    parameter int G1_OCT = 'o155,
    parameter int DOUBTW = 2,            // bits of doubt per code bit, 0 = hard only
    parameter int SPREAD = (K == 9) ? 10 : (K == 7) ? 8 : (K == 5) ? 5 : 2*(K-1) + 1,
    parameter int DW     = (DOUBTW > 0) ? DOUBTW : 1,
    parameter int PMW    = 0,            // metric bits; 0 = wide enough for the whole range
    // 1: the metric memory can be lent out as 2^(K-2) bytes while the decoder
    // is in reset (lend_* ports; the CCSDS transmitter's parity, rs_par_mem).
    parameter bit LEND   = 1'b0
) (
    input  wire          clk,
    input  wire          rst,

    input  wire          rx_sym_valid,
    output wire          rx_sym_ready,
    input  wire  [1:0]   rx_sym,         // {c0, c1}
    input  wire [2*DW-1:0] rx_doubt,     // {c0, c1}
    input  wire          force_state0,

    output wire          dec_bit_valid,
    output wire          dec_bit,
    output wire [DW-1:0] sym_cost,       // growth of the best metric, valid with sym_done
    output wire          sym_done,

    // Metric memory on loan (LEND; tie lend to 0 otherwise). lend must come
    // with rst high. Byte n is read in the cycle with lend_cnt = n, and with
    // lend_run high lend_wr is written to it in the next cycle (from flops).
    input  wire          lend,
    input  wire [K-3:0]  lend_cnt,
    input  wire          lend_run,
    input  wire [7:0]    lend_wr,
    output wire [7:0]    lend_rd
);
  localparam int M    = K - 1;
  localparam int S    = 1 << M;
  localparam int AW   = M - 1;
  localparam int MAG  = (1 << DW) - 1;
  localparam int W    = (PMW > 0) ? PMW : $clog2(SPREAD * MAG + 1);
  localparam int PW   = $clog2(M);
  localparam logic [K-1:0] G0 = K'(G0_OCT);
  localparam logic [K-1:0] G1 = K'(G1_OCT);

  generate
    if (!G0[0] || !G0[M] || !G1[0] || !G1[M])
      initial $fatal(1, "viterbi_core_ip: generators must tap the first and last bit");
    if (ROWS - NDEC + 1 > NDEC * (S/2 + 2) - 1)
      initial $fatal(1, "viterbi_core_ip: traceback longer than NDEC symbol periods");
    if ((1 << W) < 2*MAG + 2)
      initial $fatal(1, "viterbi_core_ip: PMW too small");
    if (LEND && W < 4)
      initial $fatal(1, "viterbi_core_ip: a loan needs metric words of 4 bits");
  endgenerate

  // ---- control: one flop per phase, none set = idle (an upset runs out) ----
  reg           sweep, drain, commit, rdy_q;
  reg  [AW-1:0] cnt;
  wire          accept = rx_sym_valid & rdy_q;
  wire          last   = &cnt;
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      sweep <= 1'b0; drain <= 1'b0; commit <= 1'b0; rdy_q <= 1'b1;
    end else begin
      sweep  <= accept | (sweep & ~last);
      drain  <= sweep & last;
      commit <= drain;
      rdy_q  <= ~(accept | sweep);       // ready in COMMIT and while idle
    end
  end
  always_ff @(posedge clk or posedge rst) begin
    if (rst)        cnt <= '0;
    else if (sweep) cnt <= cnt + 1'b1;   // back at 0 after S/2 butterflies
  end
  assign rx_sym_ready = rdy_q;

  // ---- symbol ----
  reg [1:0]      sym;
  reg [2*DW-1:0] doubt;
  always_ff @(posedge clk) if (accept) begin sym <= rx_sym; doubt <= rx_doubt; end
  wire [DW-1:0] mag0, mag1;
  generate
    if (DOUBTW > 0) begin : g_soft
      assign mag0 = ~doubt[DW +: DW];    // MAG - doubt
      assign mag1 = ~doubt[0  +: DW];
    end else begin : g_hard
      assign mag0 = '1;
      assign mag1 = '1;
      wire _unused = ^doubt;
    end
  endgenerate

  // ---- rotation counter: moves on after COMMIT ----
  // A value that is no rotation is left by the next step (>= in the wrap).
  reg [PW-1:0] p;
  wire         p_last = (p >= PW'(M - 1));
  always_ff @(posedge clk or posedge rst) begin
    if (rst)         p <= '0;
    else if (commit) p <= p_last ? '0 : p + 1'b1;
  end
  wire [M-1:0] p_oh = M'(1) << p;
  wire [M-1:0] flip;
  genvar gb, gf;
  generate
    for (gb = 0; gb < M; gb = gb + 1) begin : g_flip
      assign flip[gb] = p_oh[M-1-gb];
    end
  endgenerate

  // ---- expected symbol of the butterfly's "own" branches ----
  // Address bit b holds state bit k = (b + r) mod M, which generator bit k+1
  // taps. The flipped bit is left out: its two taps cancel on own branches.
  wire [M-1:0] m0, m1;
  generate
    for (gb = 0; gb < M; gb = gb + 1) begin : g_mask
      wire [M-1:0] t0, t1;
      for (gf = 0; gf < M; gf = gf + 1) begin : g_rot
        localparam int KB = (gb + gf) % M;
        assign t0[gf] = p_oh[gf] & (KB != M-1) & G0[KB + 1];
        assign t1[gf] = p_oh[gf] & (KB != M-1) & G1[KB + 1];
      end
      assign m0[gb] = |t0;
      assign m1[gb] = |t1;
    end
  endgenerate
  wire [M-1:0] a0 = {^cnt, cnt};         // the bank 0 address of butterfly cnt
  wire [1:0] lab = {^(a0 & m0), ^(a0 & m1)};
  wire d0 = lab[1] ^ sym[1];             // expected bit disagrees with the received one
  wire d1 = lab[0] ^ sym[0];
  wire [DW:0] bm_e = (DW+1)'( d0 ? mag0 : '0) + (DW+1)'( d1 ? mag1 : '0);
  wire [DW:0] bm_n = (DW+1)'(!d0 ? mag0 : '0) + (DW+1)'(!d1 ? mag1 : '0);

  // ---- metrics ----
  // First symbol after reset: state 0 reads as 0, every other state as INIT.
  localparam logic [W-1:0] INIT = W'(1 << (W-1));
  reg             first;
  wire [W-1:0]    rd0, rd1, nx0, nx1;
  wire            dn0, dn1;
  reg  [W-1:0]    pm0_q, pm1_q;
  reg             dec0_q, dec1_q;
  reg             vld_q;
  reg  [DW-1:0]   delta;
  wire [AW-1:0]   wr_cnt;
  wire [S-1:0]    dec_row;
  wire [W-1:0]    in0 = first ? ((cnt == '0) ? '0 : INIT) : rd0;
  wire [W-1:0]    in1 = first ? INIT : rd1;

  // On loan a byte is the low four bits of a butterfly's two words.
  wire          lent    = LEND & lend;
  wire [AW-1:0] pm_cnt  = lent ? lend_cnt : cnt;
  wire          pm_run  = lent ? lend_run : sweep;
  wire [M-1:0]  pm_flip = lent ? {1'b1, {(M-1){1'b0}}} : flip;
  wire [W-1:0]  pm_wr0  = lent ? W'(lend_wr[3:0]) : pm0_q;
  wire [W-1:0]  pm_wr1  = lent ? W'(lend_wr[7:4]) : pm1_q;
  assign lend_rd = {4'(rd1), 4'(rd0)};

  pm_mem #(.M(M), .W(W), .DEC(PACK == 0)) u_pm (
    .clk(clk), .cnt(pm_cnt), .run(pm_run), .flip(pm_flip),
    .rd0(rd0), .rd1(rd1), .wr0(pm_wr0), .wr1(pm_wr1), .dec0(dec0_q & ~lent), .dec1(dec1_q & ~lent),
    .wr_cnt(wr_cnt), .dec_row(dec_row)
  );
  // PACK = 2 needs the tie rule that leaves no split at equal branch costs
  acs_bfly #(.W(W), .BW(DW+1), .DW(DW), .TIE0(PACK == 2), .SAT(PMW > 0)) u_acs (
    .pm0(in0), .pm1(in1), .bm_e(bm_e), .bm_n(bm_n), .delta(delta),
    .nx0(nx0), .nx1(nx1), .dec0(dn0), .dec1(dn1)
  );
  always_ff @(posedge clk) begin
    pm0_q <= nx0; pm1_q <= nx1; dec0_q <= dn0; dec1_q <= dn1;
  end
  always_ff @(posedge clk or posedge rst) begin
    if (rst) begin
      vld_q <= 1'b0; first <= 1'b1;
    end else begin
      vld_q <= sweep;
      if (commit) first <= 1'b0;
    end
  end

  // ---- minimum and where it is ----
  // The minimum is at most MAG, so only metrics that small can be it, and DW
  // bits are enough to compare them.
  wire          c0 = ~|pm0_q[W-1:DW];
  wire          c1 = ~|pm1_q[W-1:DW];
  wire          pick1 = c1 & (~c0 | (pm1_q[DW-1:0] < pm0_q[DW-1:0]));
  wire [DW-1:0] cand  = pick1 ? pm1_q[DW-1:0] : pm0_q[DW-1:0];
  reg           best_v, best_bank;
  reg  [DW-1:0] best_m;
  reg  [AW-1:0] best_n;
  wire          take = vld_q & (c0 | c1) & (~best_v | (cand <= best_m));
  always_ff @(posedge clk or posedge rst) begin
    if (rst)         best_v <= 1'b0;
    else if (commit) best_v <= 1'b0;
    else if (take)   best_v <= 1'b1;
  end
  always_ff @(posedge clk) begin
    if (take) begin
      best_m <= cand; best_bank <= pick1; best_n <= wr_cnt;
    end
  end
  // No metric of MAG or less in a whole sweep cannot happen in normal running (the minimum is at most
  // MAG), only after an upset. Then every metric is above MAG, so taking MAG off is safe, and it brings
  // them back down: with saturating metrics nothing else would (they stay pinned at the top).
  always_ff @(posedge clk or posedge rst) begin
    if (rst)         delta <= '0;
    else if (commit) delta <= best_v ? best_m : DW'(MAG);
  end
  assign sym_cost = best_m;
  assign sym_done = commit;

  // ---- survivors and traceback ----
  // Loaded in COMMIT with this symbol's row and best address; then one row a
  // clock, newest first.
  wire [M-1:0] best_a = {^best_n, best_n} ^ (flip & {M{best_bank}});
  wire         tb_busy;
  surv_unit #(.M(M), .ROWS(ROWS), .NDEC(NDEC), .PACK(PACK), .G0_OCT(G0_OCT), .G1_OCT(G1_OCT)) u_surv (
    .clk(clk), .rst(rst),
    .dec_row(dec_row), .run(sweep), .lab(lab), .dec0(dec0_q), .dec1(dec1_q),
    .drain(drain), .commit(commit), .p(p), .best_a(best_a), .force_state0(force_state0),
    .busy(tb_busy), .dec_bit_valid(dec_bit_valid), .dec_bit(dec_bit)
  );
  wire _unused_tb = &{tb_busy, 1'b0};
endmodule

`default_nettype wire
