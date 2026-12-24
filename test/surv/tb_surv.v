`timescale 1ns/1ps
// Replays a symbol file through viterbi_core_ip (with surv_unit) and compares
// every decoded bit with model_surv.py's. After test/ip/tb_ip.v.
module tb_surv;
  parameter K = 7, ROWS = 24, NDEC = 1, PACK = 0, DOUBTW = 2, N = 1000, NE = 1, GAPS = 0;
  localparam DW = (DOUBTW > 0) ? DOUBTW : 1;
  reg clk = 0, rst = 1; always #5 clk = ~clk;
  reg v = 0; reg [5:0] x = 0; wire rdy, bv, b, done; wire [DW-1:0] cost;
  reg [5:0] in [0:N-1]; reg ex [0:NE-1];
  integer i = 0, n = 0, bad = 0, cyc = 0, first_cyc = 0, last_cyc = 0;
  reg [1023:0] pre;
  wire [2*DW-1:0] dbt = (DOUBTW > 0) ? x[3:0] : 0;
  localparam G0 = (K==5) ? 'o23 : (K==6) ? 'o65 : (K==9) ? 'o561 : 'o117;
  localparam G1 = (K==5) ? 'o35 : (K==6) ? 'o57 : (K==9) ? 'o753 : 'o155;
`ifdef GL        // a synthesised netlist: the parameters are in it
  viterbi_core_ip dut (
`else
  viterbi_core_ip #(.K(K), .ROWS(ROWS), .NDEC(NDEC), .PACK(PACK), .DOUBTW(DOUBTW), .G0_OCT(G0), .G1_OCT(G1)) dut (
`endif
    .clk(clk), .rst(rst), .rx_sym_valid(v), .rx_sym_ready(rdy), .rx_sym(x[5:4]), .rx_doubt(dbt),
    .force_state0(1'b0), .dec_bit_valid(bv), .dec_bit(b), .sym_cost(cost), .sym_done(done));
  initial begin
    if (!$value$plusargs("pre=%s", pre)) $finish;
    $readmemh({pre, ".in"}, in); $readmemb({pre, ".exp"}, ex);
    repeat (4) @(posedge clk); #1 rst = 0;
  end
  always @(posedge clk) begin
    cyc <= cyc + 1;
    if (!rst) begin
      if (v && rdy) begin
        i = i + 1; if (i == 1) first_cyc = cyc; last_cyc = cyc;
      end
      if (bv) begin
        if (n >= NE || b !== ex[n]) begin bad = bad + 1; if (bad < 5) $display("bit %0d: got %b want %b", n, b, ex[n]); end
        n = n + 1;
      end
      // all symbols in and the last burst over
      if ((i == N && cyc > last_cyc + 400) || cyc > N*400) begin
        $display("%s bits %0d/%0d mismatches %0d, clocks/symbol %0.2f", (bad==0 && n==NE) ? "PASS" : "FAIL", n, NE, bad, (1.0*(last_cyc-first_cyc))/(N-1));
        $finish;
      end
      v <= #1 (i < N) && (GAPS ? ($random % 3 == 0) : 1'b1);
      if (i < N) x <= #1 in[i];
    end
  end
endmodule
