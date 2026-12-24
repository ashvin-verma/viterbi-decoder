`default_nettype none
`timescale 1ns / 1ps

module tb ();

  // No dump from here: `make WAVES=1` has cocotb add one (sim_build/<build>/tb.fst).
  // Both tops have the same pins; TOP_V1 (make TOP=v1) picks the first chip.

  // Expose clock/reset so cocotb can drive them.
  reg clk;
  reg rst_n;

  // TT wrapper interface
  reg  [7:0] ui_in;
  wire [7:0] uo_out;
  reg  [7:0] uio_in;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;
  reg        ena;

`ifdef USE_POWER_PINS
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  // Expose the Viterbi-level signals for cocotb convenience
  // Inputs (directly mapped to ui_in bits):
  //   ui_in[0] = rx_sym_valid
  //   ui_in[2:1] = rx_sym[1:0]
  //   ui_in[3] = force_state0
  // Outputs (from uo_out bits):
  //   uo_out[0] = dec_bit_valid
  //   uo_out[1] = dec_bit
  //   uo_out[2] = rx_sym_ready

  // Clock generation (100 MHz default)
  initial begin
    clk = 0;
    forever #5 clk = ~clk;
  end

  // Default signal initialization; cocotb will drive thereafter.
  initial begin
    rst_n   = 1'b0;
    ui_in   = 8'b0;
    uio_in  = 8'b0;
    ena     = 1'b1;
  end

`ifdef TOP_V1
  tt_um_ashvin_viterbi
`ifndef GL_TEST
  #(
`ifdef TB_K_VAL
      .K(`TB_K_VAL),
`endif
`ifdef TB_D_VAL
      .D_TB(`TB_D_VAL),
`endif
`ifdef TB_G0_VAL
      .G0_OCT(`TB_G0_VAL),
`endif
`ifdef TB_G1_VAL
      .G1_OCT(`TB_G1_VAL),
`endif
      .RATE(2)
  )
`endif
  dut (
`ifdef USE_POWER_PINS
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in   (ui_in),
      .uo_out  (uo_out),
      .uio_in  (uio_in),
      .uio_out (uio_out),
      .uio_oe  (uio_oe),
      .ena     (ena),
      .clk     (clk),
      .rst_n   (rst_n)
  );
`else
  tt_um_ashvin_viterbi2
  dut (
`ifdef USE_POWER_PINS
      .VPWR(VPWR),
      .VGND(VGND),
`endif
      .ui_in   (ui_in),
      .uo_out  (uo_out),
      .uio_in  (uio_in),
      .uio_out (uio_out),
      .uio_oe  (uio_oe),
      .ena     (ena),
      .clk     (clk),
      .rst_n   (rst_n)
  );
`endif

`ifndef GL_TEST
`ifdef TOP_V1
  // ---------------------------------------------------------------------
  // RTL only: what the decoder core relies on when the traceback of one
  // symbol runs during the sweep of the next (see viterbi_core.v). Each
  // violation counts in core_check_errors; test.py asserts it stays 0.
  // Values are those before the clock edge.
  // ---------------------------------------------------------------------
  reg  [31:0] core_check_errors = 0;
  reg         core_check_off = 0;      // set by the test that upsets registers
  reg  [15:0] chk_ptr_q = 0, chk_ptr_start = 0;
  reg         chk_strobe_q = 0, chk_rst_q = 1;
  reg  [31:0] chk_starts = 0, chk_bits = 0, chk_syms = 0, chk_moves = 0;
  wire        chk_rst    = dut.viterbi_core_inst.rst;
  wire [15:0] chk_ptr    = dut.viterbi_core_inst.surv_wr_ptr;
  wire        chk_busy   = dut.viterbi_core_inst.tb_busy;
  wire        chk_strobe = dut.viterbi_core_inst.surv_clr_strobe |
                           dut.viterbi_core_inst.surv_wr_strobe;

  task core_check_fail(input [8*56-1:0] what);
    if (!core_check_off) begin
      core_check_errors = core_check_errors + 1;
      if (core_check_errors <= 10)
        $display("CORE CHECK FAILED at %0t: %0s", $time, what);
    end
  endtask

  // The counts clear as the core does, asynchronously: a reset pulse between
  // two clock edges restarts it too.
  always @(posedge clk or posedge chk_rst) begin
    if (chk_rst) begin
      chk_starts <= 0;
      chk_bits   <= 0;
      chk_syms   <= 0;
      chk_moves  <= 0;
      chk_rst_q  <= 1'b1;
    end else begin
      // A row is written only when no burst is reading the ring ...
      if (chk_strobe && chk_busy)
        core_check_fail("row strobe while a burst is running");
      // ... into the row of this symbol: the pointer has moved on once for
      // every symbol taken ...
      if (chk_strobe && chk_syms != chk_moves)
        core_check_fail("row strobe before the row pointer moved on");
      // ... and it moves a whole cycle or more away from the strobes.
      if ((chk_strobe || chk_strobe_q) && chk_ptr != chk_ptr_q)
        core_check_fail("row pointer moved next to a row strobe");
      // The row pointer holds for the whole burst.
      if (chk_busy && chk_ptr != chk_ptr_start)
        core_check_fail("row pointer moved during a burst");
      // A burst starts in WRITE, with the traceback idle.
      if (dut.viterbi_core_inst.tb_start) begin
        if (chk_busy)
          core_check_fail("tb_start while a burst is running");
        if (!dut.viterbi_core_inst.st_write)
          core_check_fail("tb_start outside WRITE");
        chk_ptr_start <= chk_ptr;
        chk_starts    <= chk_starts + 1;
      end
      // One decoded bit per burst, none lost and none extra.
      if (dut.viterbi_core_inst.dec_bit_valid) chk_bits <= chk_bits + 1;
      if (chk_starts - chk_bits > 1)
        core_check_fail("bursts and decoded bits out of step");
      if (dut.viterbi_core_inst.accept_sym) chk_syms  <= chk_syms + 1;
      // A move seen on the first edge after a reset belongs to that reset, or
      // to a symbol the reset dropped.
      if (chk_ptr != chk_ptr_q && !chk_rst_q) chk_moves <= chk_moves + 1;
      if (chk_syms - chk_moves > 1)
        core_check_fail("symbols and row pointer out of step");
      chk_rst_q <= 1'b0;
    end
  end

  always @(posedge clk) begin
    chk_ptr_q    <= chk_ptr;
    chk_strobe_q <= chk_strobe;
  end

`else
  // ---------------------------------------------------------------------
  // RTL only, second chip: what the latch memories of the in-place core
  // rely on (the rule in src/vit_tech.v), which holds by construction and
  // not by anything a timer or a decoded bit would show at once. Each
  // violation counts in core_check_errors; test.py asserts it stays 0.
  // Sampled at the rising edge: the values of the cycle that just ended.
  // (K = 7: 16 words in each half of a metric bank.)
  // ---------------------------------------------------------------------
  reg  [31:0] core_check_errors = 0;
  reg         core_check_off = 0;      // set by the test that upsets registers

  task core_check_fail(input [8*56-1:0] what);
    if (!core_check_off) begin
      core_check_errors = core_check_errors + 1;
      if (core_check_errors <= 10)
        $display("CORE CHECK FAILED at %0t: %0s", $time, what);
    end
  endtask

  wire        chk_rst   = dut.u_core.rst;
  wire        chk_lent  = dut.u_core.lent;
  wire        chk_sweep = dut.u_core.sweep;
  // A write enable after the flop of its pulse cell: high in the cycle whose
  // first half is the pulse (latch builds) or at whose end the word is
  // written (flop build).
  wire        chk_w_ev  = dut.u_core.u_pm.u_pe.a;
  wire        chk_w_od  = dut.u_core.u_pm.u_po.a;
  // The survivor rows (surv_array): the pulse cell in the latch builds, the
  // registered write enable in the flop build. The 5-bit groups of a packed
  // row (surv_unit, PACK = 2) have a pulse cell in every build.
`ifdef VITERBI_GF180
`define TB_ROWS_LATCH
`elsif VITERBI_SKY130
`define TB_ROWS_LATCH
`elsif VITERBI_LATCH
`define TB_ROWS_LATCH
`endif
`ifdef TB_ROWS_LATCH
  wire        chk_w_row = dut.u_core.u_surv.u_rows.u_p.a;
`else
  wire        chk_w_row = dut.u_core.u_surv.u_rows.wr_q;
`endif
  wire        chk_w_grp = dut.u_core.u_surv.g_pack.u_gp.a;
  wire [7:0]  chk_grp   = dut.u_core.u_surv.g_pack.gcnt;
  wire [4:0]  chk_grp_d = dut.u_core.u_surv.g_pack.code;
  wire [63:0] chk_row_d = dut.u_core.u_surv.row_w;
  wire        chk_f0    = dut.u_core.u_pm.flip[0];
  wire        chk_c0    = dut.u_core.u_pm.cnt[0];
  // pulse and word address of the four halves of the metric memory
  wire [3:0]  chk_w_half = {chk_f0 ? chk_w_ev : chk_w_od, chk_f0 ? chk_w_od : chk_w_ev,
                            chk_w_od, chk_w_ev};
  wire [3:0]  chk_a0 = dut.u_core.u_pm.a[0];
  wire [3:0]  chk_a1 = dut.u_core.u_pm.a[1];
  wire [3:0]  chk_a2 = dut.u_core.u_pm.a[2];
  wire [3:0]  chk_a3 = dut.u_core.u_pm.a[3];
  wire [15:0] chk_a  = {chk_a3, chk_a2, chk_a1, chk_a0};
  wire [15:0] chk_row = {dut.u_core.u_surv.w_hi, dut.u_core.u_surv.w_lo};
  // row numbers: written, and read by the traceback (hi * NL + lo)
  wire [15:0] chk_row_w = dut.u_core.u_surv.w_hi * dut.u_core.u_surv.NL + dut.u_core.u_surv.w_lo;
  wire [15:0] chk_row_t = dut.u_core.u_surv.t_hi * dut.u_core.u_surv.NL + dut.u_core.u_surv.t_lo;
  // The metrics read in this cycle are used: by the butterfly in a sweep, by
  // the transmitter's parity update while it runs or looks at P[31].
  wire        chk_rd = chk_lent ? (dut.u_core.lend_run | ~dut.g_txmem.u_par.busy)
                                : (chk_sweep & ~dut.u_core.first);
  // The two results of this cycle's butterfly, not cut to the metric width,
  // and the largest metric its width W holds.
  wire signed [8:0] chk_nx0 = $signed({4'b0, dut.u_core.dn0 ? dut.u_core.in1 : dut.u_core.in0})
                            + $signed({6'b0, dut.u_core.dn0 ? dut.u_core.bm_n : dut.u_core.bm_e})
                            - $signed({7'b0, dut.u_core.delta});
  wire signed [8:0] chk_nx1 = $signed({4'b0, dut.u_core.dn1 ? dut.u_core.in0 : dut.u_core.in1})
                            + $signed({6'b0, dut.u_core.dn1 ? dut.u_core.bm_n : dut.u_core.bm_e})
                            - $signed({7'b0, dut.u_core.delta});
  wire signed [9:0] chk_wmax = (10'sd1 <<< dut.u_core.W) - 10'sd1;
  wire signed [9:0] chk_sat0 = (chk_nx0 > chk_wmax) ? chk_wmax : chk_nx0;
  wire signed [9:0] chk_sat1 = (chk_nx1 > chk_wmax) ? chk_wmax : chk_nx1;

  reg         chk_w_ev_q = 0, chk_w_od_q = 0, chk_w_row_q = 0, chk_w_grp_q = 0, chk_lent_q = 0;
  reg  [15:0] chk_a_q = 0, chk_row_q = 0;
  reg  [7:0]  chk_grp_q = 0;
  reg  [31:0] chk_starts = 0, chk_bits = 0;
  integer     chk_h;
  // The data of a survivor row and of a packed group at the falling edge,
  // where the pulse of the latch builds ends.
  reg  [63:0] chk_row_d_fall = 0;
  reg  [4:0]  chk_grp_d_fall = 0;
  always @(negedge clk) begin
    chk_row_d_fall <= chk_row_d;
    chk_grp_d_fall <= chk_grp_d;
  end

  always @(posedge clk) begin
    // No write enable in two cycles running (a pulse cell gives one pulse).
    if ((chk_w_ev && chk_w_ev_q) || (chk_w_od && chk_w_od_q) || (chk_w_row && chk_w_row_q) ||
        (chk_w_grp && chk_w_grp_q))
      core_check_fail("write enable in two cycles running");
    // The word select of a pulse settled a cycle before it. (Not in a cycle
    // that ends in reset, nor across a change of transmit mode. The core's
    // reset is asynchronous, from rst_n or ui_in[6]: when it falls into a
    // sweep the counters clear under a running pulse, which then lands on
    // whatever word. That is allowed for: the first sweep after reset and
    // the first byte of the transmitter each write every word before reading
    // any, and test_tx_excursion_* and test_v2 check the decoded bits and the
    // parity after exactly that.)
    for (chk_h = 0; chk_h < 4; chk_h = chk_h + 1)
      if (chk_w_half[chk_h] && !chk_rst && chk_lent == chk_lent_q &&
          chk_a[4*chk_h +: 4] != chk_a_q[4*chk_h +: 4])
        core_check_fail("metric word select changed into its write pulse");
    // (The row select likewise, when the reset falls into COMMIT: no traceback
    // starts until every row has been written again.)
    if (chk_w_row && !chk_rst && chk_row != chk_row_q)
      core_check_fail("survivor row select changed into its write pulse");
    if (chk_w_grp && !chk_rst && chk_grp != chk_grp_q)
      core_check_fail("packed group select changed into its write pulse");
    // The data of a row or a group holds from the end of the pulse to the
    // edge that ends the write cycle (the latch builds write at the falling
    // edge, the flop build at the rising one).
    if (chk_w_row && !chk_rst && chk_row_d !== chk_row_d_fall)
      core_check_fail("survivor row data changed after its write pulse");
    if (chk_w_grp && !chk_rst && chk_grp_d !== chk_grp_d_fall)
      core_check_fail("packed group data changed after its write pulse");
    // The row copies the groups in its write cycle: none is written then.
    if (chk_w_grp && chk_w_row)
      core_check_fail("packed group written with the survivor row");
    // Nothing reads a word in the cycle it is written.
    if (chk_rd && (chk_w_half[chk_c0] || chk_w_half[2 + (chk_c0 ^ chk_f0)]))
      core_check_fail("metric word read in the cycle it is written");
    // The survivor row is written in COMMIT, with no traceback burst reading.
    if (chk_w_row && !chk_rst && !dut.u_core.commit)
      core_check_fail("survivor row written outside COMMIT");
    if (chk_w_row && dut.u_core.tb_busy)
      core_check_fail("survivor row written during a traceback burst");
    chk_w_ev_q  <= chk_w_ev;
    chk_w_od_q  <= chk_w_od;
    chk_w_row_q <= chk_w_row;
    chk_w_grp_q <= chk_w_grp;
    chk_grp_q   <= chk_grp;
    chk_lent_q  <= chk_lent;
    chk_a_q     <= chk_a;
    chk_row_q   <= chk_row;
  end

  // The counts clear as the core does, asynchronously.
  always @(posedge clk or posedge chk_rst) begin
    if (chk_rst) begin
      chk_starts <= 0;
      chk_bits   <= 0;
    end else begin
      // One phase at a time, and ready exactly in COMMIT and while idle.
      if (dut.u_core.sweep + dut.u_core.drain + dut.u_core.commit > 1)
        core_check_fail("two phases at once");
      if (dut.u_core.rdy_q != !(dut.u_core.sweep | dut.u_core.drain))
        core_check_fail("ready outside COMMIT and idle");
      // The rotation counters and the row numbers stay in their ranges.
      if (dut.u_core.p > 5 || dut.u_core.u_surv.tb_p > 5 ||
          chk_row_w >= dut.u_core.ROWS || chk_row_t >= dut.u_core.ROWS)
        core_check_fail("row counter off its range");
      // A metric never goes below 0, and one above what its width holds is
      // written as all ones (PMW: saturating metrics).
      if (chk_sweep && (chk_nx0 < 0 || chk_nx1 < 0)) begin
        if (!core_check_off && core_check_errors < 10)
          $display("metrics %0d %0d", chk_nx0, chk_nx1);
        core_check_fail("metric below 0");
      end
      if (chk_sweep && ($signed({1'b0, dut.u_core.nx0}) != chk_sat0 ||
                        $signed({1'b0, dut.u_core.nx1}) != chk_sat1))
        core_check_fail("metric not saturated at the top of its width");
      // One decoded bit per traceback burst, none lost and none extra.
      if (dut.u_core.commit && dut.u_core.u_surv.warm_nx) chk_starts <= chk_starts + 1;
      if (dut.u_core.u_surv.dec_bit_valid) chk_bits <= chk_bits + 1;
      if (chk_starts - chk_bits > 1)
        core_check_fail("bursts and decoded bits out of step");
      if (dut.u_core.commit && dut.u_core.tb_busy)
        core_check_fail("COMMIT while a traceback burst is running");
    end
  end
`endif
`endif

endmodule
