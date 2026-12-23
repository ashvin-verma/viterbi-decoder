`timescale 1ns/1ps
// The transmitter of project_v2 (parity in the metric memory) against ccsds_tx with its own parity
// flops, which the cocotb suite checks against gr-satellites: same bytes in, same symbols out.
module tb_tx;
  parameter FRAMES = 3, RS = 1, RAND = 1, RATE = 0, STALL = 0;
  localparam NB = RS ? 223 : 60;
  reg clk = 0, rst_n = 0; always #5 clk = ~clk;
  reg [7:0] data [0:FRAMES*NB-1];
  integer i;
  initial begin for (i = 0; i < FRAMES*NB; i = i + 1) data[i] = $random; end

  // device under test, through the pins
  reg tx = 0, a_v = 0, a_first = 0, a_rdy = 1; reg [7:0] a_byte = 0;
  wire [7:0] uo, uio_out, uio_oe;
  wire [7:0] ui  = {1'b0, tx, 1'b0, a_rdy, RS[0], RAND[0], a_first, a_v};
  wire [7:0] uio = tx ? a_byte : {5'b0, 3'(RATE)};
  tt_um_ashvin_viterbi2 dut (.ui_in(ui), .uo_out(uo), .uio_in(uio), .uio_out(uio_out), .uio_oe(uio_oe),
                             .ena(1'b1), .clk(clk), .rst_n(rst_n));
  // reference
  reg b_v = 0, b_first = 0; reg [7:0] b_byte = 0;
  wire b_in_ready, b_ov, b_of, b_os; wire [1:0] b_sym;
  ccsds_tx #(.EXT_PAR(0)) u_ref (.clk(clk), .rst(~rst_n | ~tx), .rand_en(RAND[0]), .conv_bypass(1'b0), .rs_en(RS[0]),
    .punc_cfg(3'(RATE)), .in_valid(b_v), .in_first(b_first), .in_byte(b_byte), .in_ready(b_in_ready),
    .out_valid(b_ov), .out_sym(b_sym), .out_first(b_of), .out_single(b_os), .out_ready(1'b1),
    .par_shift(), .par_fresh(), .par_tap(), .par_top(8'h00), .par_upd(), .par_consume(), .par_z(), .par_busy(1'b0));

  reg [3:0] qa [0:400000]; reg [3:0] qb [0:400000];
  integer na = 0, nb = 0, ia = 0, ib = 0, bad = 0, k, cyc = 0, lasta = 0;
  initial begin repeat (4) @(posedge clk); #1 rst_n = 1; repeat (3) @(posedge clk); #1 tx = 1; end
  always @(posedge clk) begin
    cyc <= cyc + 1;
    if (tx) begin
      if (a_v && uo[0]) ia = ia + 1;
      if (b_v && b_in_ready) ib = ib + 1;
      if (uo[1] && a_rdy) begin qa[na] = {uo[5], uo[4], uo[3], uo[2]}; na = na + 1; lasta = cyc; end
      if (b_ov) begin qb[nb] = {b_os, b_of, b_sym}; nb = nb + 1; end
      a_v <= #1 (ia < FRAMES*NB); a_byte <= #1 data[ia]; a_first <= #1 (ia % NB == 0);
      b_v <= #1 (ib < FRAMES*NB); b_byte <= #1 data[ib]; b_first <= #1 (ib % NB == 0);
      a_rdy <= #1 STALL ? ($random % 4 != 0) : 1'b1;
      if (ia == FRAMES*NB && ib == FRAMES*NB && cyc > lasta + 3000) begin
        for (k = 0; k < na && k < nb; k = k + 1) if (qa[k] !== qb[k]) begin bad = bad + 1; if (bad < 4) $display("symbol %0d: got %h want %h", k, qa[k], qb[k]); end
        $display("%s rs=%0d rand=%0d rate=%0d stall=%0d: symbols %0d vs %0d, mismatches %0d", (bad==0 && na==nb && na>0) ? "PASS" : "FAIL", RS, RAND, RATE, STALL, na, nb, bad);
        $finish;
      end
    end
    if (cyc > 3000000) begin $display("FAIL timeout ia=%0d ib=%0d na=%0d nb=%0d", ia, ib, na, nb); $finish; end
  end
endmodule
