`timescale 1ns/1ps
// Self-test mode of project_v2: clean run passes, sparse channel errors are corrected, a burst fails.
module tb_bist;
  parameter CASE = 0;      // 0 clean, 1 one flipped code bit every 40 symbols, 2 a burst of 14 flipped symbols
  reg clk = 0, rst_n = 0; always #5 clk = ~clk;
  reg started = 0; reg [1:0] flip = 0; integer nsym = 0, nbit = 0, nerr = 0;
  wire [7:0] uo, uio_out, uio_oe;
  wire [7:0] ui  = {1'b0, 1'b0, 1'b0, 1'b0, 1'b0, flip, started};
  wire [7:0] uio = started ? 8'h00 : 8'h70;
  tt_um_ashvin_viterbi2 dut (.ui_in(ui), .uo_out(uo), .uio_in(uio), .uio_out(uio_out), .uio_oe(uio_oe),
                             .ena(1'b1), .clk(clk), .rst_n(rst_n));
  initial begin repeat (4) @(posedge clk); #1 rst_n = 1; end
  always @(posedge clk) begin
    if (rst_n && uo[2]) started <= #1 1'b1;
    if (started && uo[2]) begin
      nsym = nsym + 1;
      flip <= #1 (CASE == 1 && nsym % 40 == 7) ? 2'b10 : (CASE == 2 && nsym >= 600 && nsym < 614) ? 2'b11 : 2'b00;
    end
    if (uo[0]) nbit = nbit + 1;
    if (uo[4]) nerr = nerr + 1;
    if (nsym == 1500) begin
      $display("%s case %0d: %0d bits, pass=%b fail=%b mismatches=%0d",
        ((CASE == 2) ? (uo[3] && !uo[5] && nerr > 0) : (uo[5] && !uo[3] && nerr == 0)) ? "PASS" : "FAIL", CASE, nbit, uo[5], uo[3], nerr);
      $finish;
    end
  end
endmodule
