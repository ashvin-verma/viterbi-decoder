// Lockstep equivalence: src/project.v (hand-written RTL) and a Chisel-emitted
// TT top get the same random pin stimulus; every output pin is compared on
// every cycle. Run with equiv/run_lockstep.sh.
//
// Defines: CHISEL_TOP (variant module name), K, D, G0, G1 (decimal), CYCLES, SEED
`default_nettype none
`timescale 1ns / 1ps

module tb_lockstep;
  reg clk = 0;
  always #5 clk = ~clk;

  reg        rst_n = 0;
  reg  [7:0] ui_in = 0;
  reg  [7:0] uio_in = 0;
  wire [7:0] uo_ref, uio_out_ref, uio_oe_ref;
  wire [7:0] uo_dut, uio_out_dut, uio_oe_dut;

  tt_um_ashvin_viterbi #(.K(`K), .D_TB(`D), .RATE(2), .G0_OCT(`G0), .G1_OCT(`G1)) ref_top (
    .ui_in(ui_in), .uo_out(uo_ref), .uio_in(uio_in), .uio_out(uio_out_ref), .uio_oe(uio_oe_ref),
    .ena(1'b1), .clk(clk), .rst_n(rst_n));

  `CHISEL_TOP dut_top (
    .ui_in(ui_in), .uo_out(uo_dut), .uio_in(uio_in), .uio_out(uio_out_dut), .uio_oe(uio_oe_dut),
    .ena(1'b1), .clk(clk), .rst_n(rst_n));

  integer cyc, mismatches, seed, phase_len, dec_bits, bytes_out;
  reg mode;
  reg [3:0] valid_density;

  initial begin
    seed = `SEED;
    mismatches = 0; dec_bits = 0; bytes_out = 0;
    mode = 0; phase_len = 0; valid_density = 8;
    repeat (4) @(negedge clk);
    rst_n = 1;
    for (cyc = 0; cyc < `CYCLES; cyc = cyc + 1) begin
      @(negedge clk);
      // Occasionally reset, change mode, or change how busy the input is.
      if (phase_len == 0) begin
        phase_len = 2000 + ($unsigned($random(seed)) % 20000);
        valid_density = $unsigned($random(seed)) % 16;
        if (($unsigned($random(seed)) % 4) == 0) mode = ~mode;
        if (($unsigned($random(seed)) % 6) == 0) begin
          rst_n = 0; @(negedge clk); @(negedge clk); rst_n = 1;
        end
      end
      phase_len = phase_len - 1;
      ui_in[0]   = (($unsigned($random(seed)) % 16) < valid_density);
      ui_in[2:1] = $random(seed);
      ui_in[3]   = (($unsigned($random(seed)) % 64) == 0);   // force_state0, rarely
      ui_in[4]   = $random(seed);                              // read_ack
      ui_in[6:5] = $random(seed);
      ui_in[7]   = mode;
      uio_in     = $random(seed);
      @(posedge clk); #1;
      if (rst_n) begin
        if (uo_ref[0] && !mode) dec_bits = dec_bits + 1;
        if (uo_ref[1] && mode) bytes_out = bytes_out + 1;
        if ({uo_ref, uio_out_ref, uio_oe_ref} !== {uo_dut, uio_out_dut, uio_oe_dut}) begin
          mismatches = mismatches + 1;
          if (mismatches <= 10)
            $display("MISMATCH cycle %0d mode %0d: ref uo=%b uio=%h oe=%h  chisel uo=%b uio=%h oe=%h",
                     cyc, mode, uo_ref, uio_out_ref, uio_oe_ref, uo_dut, uio_out_dut, uio_oe_dut);
        end
      end
    end
    $display("LOCKSTEP K=%0d D=%0d cycles=%0d mode0_decoded_bits=%0d mode1_valid_cycles=%0d mismatches=%0d %s",
             `K, `D, `CYCLES, dec_bits, bytes_out, mismatches, (mismatches == 0) ? "PASS" : "FAIL");
    $finish;
  end
endmodule
`default_nettype wire
