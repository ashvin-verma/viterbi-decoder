`default_nettype none

module tt_um_viterbi_core #(
    parameter int K       = 5,
    parameter int D       = 24,
    parameter int Wm      = 4,     // path metrics: 2^Wm > RATE*K (see acs_core)
    parameter int RATE    = 2,
    parameter int G0_OCT  = 'o23,   // default (23,35) for K=5
    parameter int G1_OCT  = 'o35,
    parameter int G2_OCT  = 'o0,
    // Rate 1/RATE for any RATE <= 8: polynomial i at G_OCT_VEC[32*i +: 32].
    // Used instead of G0/G1/G2_OCT when non-zero (see expected_bits).
    parameter logic [8*32-1:0] G_OCT_VEC = '0,
    // Unused: the metrics never overflow. Kept so old instantiations build.
    parameter int NORM    = 0,
    // 1: one path-metric bank doubles as the CCSDS transmitter's RS parity
    // register while rst holds the decoder (par_* ports; see pm_shift).
    parameter bit TX_PAR  = 1'b0
)(
    input  wire         clk,
    input  wire         rst,

    // Symbol stream in. A symbol is taken as soon as the sweep of the one
    // before it has been committed; that one's traceback runs alongside.
    input  wire         rx_sym_valid,
    output wire         rx_sym_ready,
    input  wire  [RATE-1:0]  rx_sym,

    // Decoded output (one bit per accepted symbol after warm-up)
    output wire         dec_bit_valid,
    output wire         dec_bit,

    // Tail handling
    input  wire         force_state0,

    // Debug taps (trellis capture). Unused outputs are optimized away.
    output wire         dbg_sweep,      // one ACS result per cycle while high
    output wire [K-2:0] dbg_idx,        // destination state of this ACS
    output wire [Wm-1:0] dbg_pm,        // new path metric for dbg_idx
    output wire         dbg_surv,       // survivor decision (0=pred p0, 1=p1)
    output wire         dbg_commit,     // end of one trellis step
    output wire [K-2:0] dbg_best,       // best (min-metric) state, valid at commit

    // Transmitter's RS parity chain in the path-metric flops (TX_PAR only;
    // unconnected otherwise). tx_mode must come with rst high, and par_tap and
    // par_fresh must be 0 whenever the decoder runs.
    input  wire         tx_mode,
    input  wire         par_shift,
    input  wire         par_fresh,
    input  wire [31:0]  par_tap,
    output wire [7:0]   par_top
);

    localparam int M            = (K>1)?(K-1):1;
    localparam int S            = 1 << M;
    localparam int Wb           = $clog2(RATE + 1);        // hard-decision BM width
    // Survivor rows stored. The decision read from the row of symbol t names
    // the bit that left the state there, i.e. the input bit of symbol t-M. So
    // the decoded bit D-1 symbols behind the newest symbol is read from the
    // row of symbol t-(D-1)+M, and no older row is needed: tracing on through
    // M more rows would only shift that bit down to the LSB of the state.
    localparam int ROWS         = D - M;
    localparam int TIME_W       = (ROWS>1) ? $clog2(ROWS) : 1;   // circular index width
    localparam int WARM_W       = ((D>1) ? $clog2(D) : 1) + 1;

    // Control state: IDLE -(symbol)-> INIT -> SWEEP (S cycles) [-> WAIT] ->
    // COMMIT -> WRITE -> IDLE. One flop per state except IDLE, which is "no
    // flop set". So every value of the register is a state, or several states
    // at once that each run on and out by themselves (no symbol enters while
    // any is set, but for one clock after an upset of rdy_q, and what enters
    // then runs out like the rest): a register upset costs some symbols but
    // cannot strand the machine. A one-hot register with a flop for IDLE can
    // be left with no flop set and no way out, and that is what synthesis
    // makes of an enum: the default arm of a case does not survive FSM
    // extraction.
    // st_write is read by nothing in the design since ready comes from rdy_q;
    // it names WRITE for the testbench monitor (test/tb.v), and synthesis
    // merges it with surv_wr_strobe, which is the same flop.
    /* verilator lint_off UNUSEDSIGNAL */
    logic st_init, st_sweep, st_wait, st_commit, st_write;
    /* verilator lint_on UNUSEDSIGNAL */

    // The traceback of symbol t runs during the sweep of symbol t+1. It takes
    // ROWS cycles and that sweep S: if ROWS <= S the burst is over, and the
    // row pointer has moved on (see adv_pend), before the sweep ends, whenever
    // the next symbol arrives. Otherwise the sweep waits in WAIT for both.
    localparam bit TB_FITS = (ROWS <= S);

    // Latches / indices
    logic [RATE-1:0]       rx_sym_q;
    logic                  accept_sym;
    logic [$clog2(S)-1:0]  sweep_idx;
    logic                  last_idx;

    // Trellis / ACS wires
    logic [M-1:0]          p0, p1;
    logic [RATE-1:0]       exp0, exp1;
    logic [Wb-1:0]         bm0, bm1;
    logic [Wm-1:0]         pm0, pm1, pm_out;
    logic                  surv_sel;

    // Survivor row for this symbol
    logic [S-1:0]          surv_row;

    // Best state argmin over pm_out (curr metrics at time t)
    logic [Wm-1:0]         best_metric;
    logic [Wm-1:0]         pm_delta;        // minimum of the bank being read
    logic [$clog2(S)-1:0]  best_state;

    // Registered ACS output (pipeline stage before metric write / argmin)
    logic [Wm-1:0] pm_q;
    logic [M-1:0]  idx_q;
    logic          pm_vld_q;

    // Path-metric / survivor storage control
    logic                  pm_wr_en, pm_rd_shift, swap_banks;
    logic                  first_sweep;     // metrics not yet initialized
    logic                  surv_clr_strobe; // latch-array row preset, during COMMIT
    logic                  surv_wr_strobe;  // latch-array write, the cycle after COMMIT
    logic                  best_vld;
    logic [TIME_W-1:0]     surv_wr_ptr;
    logic                  adv_pend;        // symbol taken, row pointer still to move on
    logic                  surv_advance;
    logic                  commit_ok;

    // Traceback interface
    logic                  tb_busy, tb_start;
    logic                  force_q;         // force_state0, one cycle late
    logic [TIME_W-1:0]     tb_time;
    logic [M-1:0]          tb_state;
    logic                  tb_surv_bit;

    // Warm-up counter (how many rows committed)
    logic [WARM_W-1:0]     warm_cnt;
    logic                  tb_warmed_up;

    // ------------------------------------------------------------------------
    // Handshakes / simple decodes
    // ------------------------------------------------------------------------
    // Ready does not wait for the traceback: nothing a new symbol does up to
    // its own COMMIT touches what a running burst uses.
    //   * The burst reads survivor rows; the sweep fills surv_row, which goes
    //     into a row only in WRITE. The row written then is the oldest one,
    //     the last the burst reads, so COMMIT must not come before the burst
    //     is over (commit_ok).
    //   * The burst compares against the row pointer all the way (see
    //     traceback_v2), so the pointer stays where it is until the burst is
    //     over (adv_pend), not until the next symbol is taken.
    //   * The start state was loaded when the burst began, a cycle or more
    //     before a symbol can be taken (tb_start is high in WRITE, and ready
    //     is low then).
    //
    // Ready is "no state flag set and tb_start low", taken from a flop of its
    // own. Decoded from the flags, uo_out[2] could pulse high for a few ns
    // inside a clock where one flag hands over to the next (INIT -> SWEEP,
    // SWEEP -> COMMIT, COMMIT -> WRITE) whenever the falling flag beats the
    // rising one. rdy_q is the same function a clock early, from the
    // next-state terms below: st_init comes from accept_sym, st_sweep from
    // st_init or st_sweep, st_wait and st_commit from sweep_end (st_sweep or
    // st_wait), st_write and tb_start only from st_commit. That holds from any
    // register value, so rdy_q agrees with the flags one clock after any
    // upset, its own included.
    logic rdy_q;
    always_ff @(posedge clk or posedge rst) begin
        if (rst) rdy_q <= 1'b1;
        else     rdy_q <= !(accept_sym || st_init || st_sweep || st_wait || st_commit);
    end
    assign rx_sym_ready = rdy_q;
    assign accept_sym   = rx_sym_valid && rx_sym_ready;
    assign commit_ok    = TB_FITS || (!tb_busy && !adv_pend);
    assign last_idx     = (sweep_idx == S-1);
    assign pm_wr_en     = pm_vld_q;   // ACS result is written one cycle later (see pm_q)
    assign pm_rd_shift  = st_sweep && sweep_idx[0];  // next predecessor pair
    assign swap_banks   = st_commit;

    // FSM (see the state flags above for the coding)
    wire sweep_end = (st_sweep && last_idx) || st_wait;   // all S states done
    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            st_init   <= 1'b0;
            st_sweep  <= 1'b0;
            st_wait   <= 1'b0;
            st_commit <= 1'b0;
            st_write  <= 1'b0;
        end else begin
            st_init   <= accept_sym;                          // IDLE -> INIT, a 1-cycle init pulse
            st_sweep  <= st_init || (st_sweep && !last_idx);
            st_wait   <= sweep_end && !commit_ok;             // never if TB_FITS
            st_commit <= sweep_end && commit_ok;
            st_write  <= st_commit;                           // survivor row latched; its traceback starts
        end
    end

    // Capture symbol at accept
    always_ff @(posedge clk or posedge rst) begin
        if (rst) rx_sym_q <= '0;
        else if (accept_sym) rx_sym_q <= rx_sym;
    end

    // Sweep index
    always_ff @(posedge clk or posedge rst) begin
        if (rst) sweep_idx <= '0;
        else if (accept_sym) sweep_idx <= '0;
        else if (st_sweep && !last_idx) sweep_idx <= sweep_idx + 1'b1;
    end

    // Survivor row: shift register, decision j ends at bit j after S shifts.
    // Stable from the last SWEEP edge until the next symbol's SWEEP, which
    // brackets the latch-array write strobe by at least a cycle on each side.
    always_ff @(posedge clk) begin
        if (st_sweep) surv_row <= {surv_sel, surv_row[S-1:1]};
    end

    // Survivor write strobes, each one whole cycle, straight from flops: the
    // row is preset during COMMIT and written during WRITE (see survivor_latch).
    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            surv_clr_strobe <= 1'b0;
            surv_wr_strobe  <= 1'b0;
        end else begin
            surv_clr_strobe <= sweep_end && commit_ok;
            surv_wr_strobe  <= st_commit;
        end
    end

    // ACS output register: breaks the sweep critical path (bank read -> ACS ->
    // argmin compare) at pm_out. The metric write and argmin run one cycle
    // behind the ACS; the last state's write lands on the COMMIT edge together
    // with the bank swap (or in the first cycle of WAIT, ahead of it), so
    // the symbol period is unchanged.
    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            pm_q     <= '0;
            idx_q    <= '0;
            pm_vld_q <= 1'b0;
        end else begin
            pm_q     <= pm_out;
            idx_q    <= sweep_idx;
            pm_vld_q <= st_sweep;
        end
    end

    // Argmin over the registered metrics. *_f include the candidate in pm_q,
    // which matters in COMMIT, when the last state is still in flight.
    wire                  take          = pm_vld_q && (!best_vld || (pm_q <= best_metric));  // tie-break toward later state
    wire [Wm-1:0]         best_metric_f = take ? pm_q  : best_metric;
    wire [$clog2(S)-1:0]  best_state_f  = take ? idx_q : best_state;

    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            best_metric <= '0;
            best_state  <= '0;
            best_vld    <= 1'b0;
        end else if (accept_sym) begin
            best_vld    <= 1'b0;
        end else if (take) begin
            best_metric <= pm_q;
            best_state  <= idx_q;
            best_vld    <= 1'b1;
        end
    end


    // The minimum of the metrics a sweep stored is what the next sweep
    // subtracts from the ones it writes (see acs_core). best_metric holds it
    // from COMMIT until the next sweep's first candidate; keep a copy for the
    // length of that sweep. For the first sweep it is 0, like the smallest
    // metric that sweep reads.
    always_ff @(posedge clk or posedge rst) begin
        if (rst)             pm_delta <= '0;
        else if (accept_sym) pm_delta <= best_metric;
    end

    // Until the first sweep after reset has committed, the old bank holds
    // garbage: read state 0 as 0 and every other state as INIT_OTHER instead.
    always_ff @(posedge clk or posedge rst) begin
        if (rst)                    first_sweep <= 1'b1;
        else if (st_commit)   first_sweep <= 1'b0;
    end

    // p0/p1 from destination state (sweep_idx)
    localparam logic [M-1:0] MSB_MASK = (M>0)? (1 << (M-1)) : '0;
    wire [M-1:0] base_pred = sweep_idx >> 1;
    assign p0 = base_pred;                 // input 0
    assign p1 = base_pred | MSB_MASK;      // input 1

    // Expected symbols for both candidates (input bit = sweep_idx[0])
    expected_bits #(.K(K), .RATE(RATE), .G0_OCT(G0_OCT), .G1_OCT(G1_OCT), .G2_OCT(G2_OCT), .G_OCT_VEC(G_OCT_VEC)) u_exp0 (
        .pred(base_pred), .b(sweep_idx[0]), .expected(exp0)
    );
    expected_bits #(.K(K), .RATE(RATE), .G0_OCT(G0_OCT), .G1_OCT(G1_OCT), .G2_OCT(G2_OCT), .G_OCT_VEC(G_OCT_VEC)) u_exp1 (
        .pred(p1      ), .b(sweep_idx[0]), .expected(exp1)
    );

    // Branch metric (hard decision)
    branch_metric #(.Wb(Wb), .RATE(RATE)) u_bm (
        .rx_sym(rx_sym_q), .exp_sym0(exp0), .exp_sym1(exp1), .bm0(bm0), .bm1(bm1)
    );

    // Start-up. The encoder starts in state 0, so for the first M symbols only
    // predecessor p0 = j>>1 can lie on a path from state 0: p1 has its top bit
    // set, and no such state is reachable before symbol M. Those M sweeps
    // take p0 unconditionally (the first one reading state 0 as 0). After
    // them every state holds the metric of its one path from state 0, exactly
    // what a decoder starting with infinite metrics on states 1..S-1 holds,
    // and the compares take over with the spread already within RATE*M. No
    // "infinity" has to fit in the metric width.
    //
    // At the minimum width the first sweep reads the other states as 0 too:
    // until all states descend from state 0 no metric exceeds RATE*M then, so
    // nothing overflows, and what the not-yet-reachable states hold is never
    // selected. With a bit to spare (debug builds, see project.v) they read
    // as INIT_OTHER = 2^(Wm-1), more than any path from state 0 costs during
    // start-up and small enough that RATE*(M-1) on top still fits: the debug
    // taps show them apart from real paths and dbg_best is right from the
    // first symbol.
    localparam int WM_MIN = $clog2(RATE * K + 1);      // 2^WM_MIN > RATE*K
    localparam logic [Wm-1:0] INIT_OTHER = (Wm > WM_MIN) ? Wm'(1 << (Wm-1)) : '0;
    generate
        if (Wm < WM_MIN) begin : g_wm_too_small
            initial $fatal(1, "viterbi_core: Wm=%0d too small for K=%0d RATE=%0d (need 2^Wm > RATE*K)", Wm, K, RATE);
        end
    endgenerate
    wire starting = !tb_warmed_up && (warm_cnt < WARM_W'(M));
    wire [Wm-1:0] pm0_n = first_sweep ? ((p0 == '0) ? '0 : INIT_OTHER) : pm0;
    wire [Wm-1:0] pm1_n = first_sweep ? INIT_OTHER : pm1;

    // Add-Compare-Select
    acs_core #(.Wm(Wm), .Wb(Wb)) u_acs (
        .pm0(pm0_n), .pm1(pm1_n), .bm0(bm0), .bm1(bm1), .delta(pm_delta), .force0(starting),
        .pm_out(pm_out), .surv(surv_sel)
    );

    // Path metrics: two shift-register banks (see pm_shift for the ordering)
    pm_shift #(.K(K), .Wm(Wm), .TX_PAR(TX_PAR)) u_pm (
        .clk(clk), .rst(rst),
        .rd_shift(pm_rd_shift),
        .wr_en(pm_wr_en), .wr_pm(pm_q),
        .swap_banks(swap_banks),
        .rd_pm0(pm0), .rd_pm1(pm1),
        .tx_mode(tx_mode), .tx_shift(par_shift), .tx_fresh(par_fresh),
        .tx_tap(par_tap), .tx_top(par_top)
    );

    // Survivors: latch array, one row per symbol. The row pointer moves on once
    // per symbol, between that symbol's accept and its COMMIT, so during COMMIT
    // and WRITE it names the row being written (which is also where traceback
    // starts). It does not move while a burst is running: the burst of the
    // symbol before compares against it. adv_pend remembers the accept until
    // that burst is over, which is before this symbol's COMMIT (TB_FITS, or
    // commit_ok waits for it); the row decode then has a whole cycle or more
    // to settle before the write strobes (see survivor_latch).
    always_ff @(posedge clk or posedge rst) begin
        if (rst)               adv_pend <= 1'b0;
        else if (accept_sym)   adv_pend <= 1'b1;
        else if (surv_advance) adv_pend <= 1'b0;
    end
    assign surv_advance = adv_pend && !tb_busy;

    survivor_latch #(.K(K), .D(ROWS)) u_surv (
        .clk(clk), .rst(rst),
        .advance(surv_advance),
        .clr_strobe(surv_clr_strobe), .wr_strobe(surv_wr_strobe), .surv_row(surv_row),
        .wr_ptr(surv_wr_ptr),
        .rd_time(tb_time), .rd_state(tb_state), .surv_bit(tb_surv_bit)
    );

    // Warm-up counting and TB start generation
    // TB starts on the first commit that has D symbols behind it (decision
    // depth D-1), i.e. when warm_cnt == D-1 on this commit; the ROWS newest
    // rows it reads are all written by then.
    wire this_commit = st_commit;
    wire [WARM_W-1:0] warm_cnt_next = warm_cnt + WARM_W'(this_commit);

    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            warm_cnt     <= '0;
            tb_warmed_up <= 1'b0;
        end else begin
            warm_cnt <= warm_cnt_next;
            if (!tb_warmed_up && this_commit && (warm_cnt == WARM_W'(D>0?D-1:0)))
                tb_warmed_up <= 1'b1;
        end
    end

    // Start TB on commit once warmed. tb_start is high during WRITE, and the
    // traceback loads its start point at the end of that cycle:
    //   * the row being written (the row pointer does not move while the
    //     burst runs, see adv_pend),
    //   * the best state at time t, the argmin of the sweep that has just
    //     committed: best_state takes its last candidate on the COMMIT edge
    //     (or in the first cycle of WAIT) and holds it until the next
    //     sweep, which starts two cycles or more after the load. (Not the
    //     previous symbol's best state: invisible without noise, real errors
    //     with.)
    // force_state0 counts if it is high in COMMIT or in WRITE.
    // The burst before is over by then (TB_FITS or commit_ok), so the
    // traceback is idle and takes the start.
    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            tb_start <= 1'b0;
            force_q  <= 1'b0;
        end else begin
            tb_start <= st_commit &&
                        (tb_warmed_up || (warm_cnt == WARM_W'(D>0?D-1:0)));
            force_q  <= force_state0;
        end
    end

    // Traceback burst: ROWS steps; the decision read from the oldest row is
    // the decoded bit (decision depth = D-1)
    traceback_v2 #(.K(K), .D(ROWS)) u_tb (
        .clk(clk), .rst(rst),
        .start(tb_start),
        .start_time(surv_wr_ptr),
        .start_state(best_state[M-1:0]),
        .force_state0(force_state0 | force_q),
        .tb_time(tb_time),
        .tb_state(tb_state),
        .tb_surv_bit(tb_surv_bit),
        .busy(tb_busy),
        .dec_bit_valid(dec_bit_valid),
        .dec_bit(dec_bit)
    );

    // Debug taps
    assign dbg_sweep  = st_sweep;
    assign dbg_idx    = sweep_idx;
    assign dbg_pm     = pm_out;
    assign dbg_surv   = surv_sel;
    assign dbg_commit = st_commit;
    assign dbg_best   = best_state_f;

endmodule

`default_nettype wire
