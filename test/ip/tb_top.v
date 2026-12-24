`timescale 1ns/1ps
// Mode 0 of project_v2 through the pins: symbols and doubts in, bits out, against the model.
module tb_top;
  parameter N = 1000, GAPS = 0, RATE = 0;
  reg clk = 0, rst_n = 0; always #5 clk = ~clk;
  reg v = 0; reg [5:0] x = 0;
  reg [5:0] in [0:N-1]; reg ex [0:N-1];
  integer i = 0, n = 0, bad = 0, cyc = 0, NE;
  reg [1023:0] pre;
  wire [7:0] uo, uio_out, uio_oe;
  wire [7:0] ui  = {1'b0, 1'b0, 1'b0, 1'b0, 1'b0, x[5:4], v};
  // The options stay on uio[7:4] until the chip shows ready, as the datasheet asks.
  reg started = 0;
  always @(posedge clk) if (rst_n && uo[2]) started <= #1 1'b1;
  wire [7:0] uio = started ? {4'b0, x[3:0]} : {1'b0, 3'(RATE), 4'b0};
  tt_um_ashvin_viterbi2 dut (.ui_in(ui), .uo_out(uo), .uio_in(uio), .uio_out(uio_out), .uio_oe(uio_oe),
                             .ena(1'b1), .clk(clk), .rst_n(rst_n));
  initial begin
    if (!$value$plusargs("pre=%s", pre)) $finish;
    $readmemh({pre, ".pin"}, in); $readmemb({pre, ".exp"}, ex);
    NE = N - dut.DEPTH + 1;
    repeat (4) @(posedge clk); #1 rst_n = 1;
  end
  always @(posedge clk) begin
    cyc <= cyc + 1;
    if (rst_n) begin
      if (v && uo[2]) i = i + 1;
      if (uo[0]) begin
        if (uo[1] !== ex[n]) begin bad = bad + 1; if (bad < 5) $display("bit %0d: got %b want %b", n, uo[1], ex[n]); end
        n = n + 1;
      end
      if (n == NE || cyc > N*400) begin
        $display("%s bits %0d/%0d mismatches %0d oe=%h", (bad==0 && n==NE && uio_oe==0) ? "PASS" : "FAIL", n, NE, bad, uio_oe);
        $finish;
      end
      v <= #1 started && (i < N) && (GAPS ? ($random % 3 == 0) : 1'b1);
      if (i < N) x <= #1 in[i];
    end
  end
endmodule
