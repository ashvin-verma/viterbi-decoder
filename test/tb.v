`default_nettype none
`timescale 1ns / 1ps

module tb ();

  // Dump the signals to a VCD file. You can view it with gtkwave or surfer.
  initial begin
    $dumpfile("tb.vcd");
    $dumpvars(0, tb);
    #1;
  end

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

`ifndef GL_TEST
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
`endif

endmodule
