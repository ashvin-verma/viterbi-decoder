// Functional check of the MMIO register map through the TileLink port of
// ViterbiTLHarness (sbt "runMain viterbi.chipyard.ElaborateViterbiTL <dir>").
// Default core config: K=7, D=32, (171,133). Encodes random bits (with a few
// isolated channel errors), pushes the symbols through SYM, drains BIT while
// polling STATUS, and compares with the transmitted bits.
`timescale 1ns / 1ps
module tb_viterbi_tl;
  localparam [14:0] BASE = 15'h5000;
  localparam K = 7, M = 6, D = 32, N = 300;
  localparam [6:0] G0 = 7'o171, G1 = 7'o133;

  reg clock = 0, reset = 1;
  always #5 clock = ~clock;

  reg         a_valid = 0;
  reg  [2:0]  a_opcode = 0, a_size = 2;
  reg  [14:0] a_address = 0;
  reg  [7:0]  a_mask = 0;
  reg  [63:0] a_data = 0;
  wire        a_ready, d_valid;
  wire [63:0] d_data;
  wire [2:0]  d_opcode;
  wire        d_denied;

  ViterbiTLHarness dut (
    .clock(clock), .reset(reset),
    .tl_0_a_ready(a_ready), .tl_0_a_valid(a_valid), .tl_0_a_bits_opcode(a_opcode),
    .tl_0_a_bits_param(3'd0), .tl_0_a_bits_size(a_size), .tl_0_a_bits_source(1'b0),
    .tl_0_a_bits_address(a_address), .tl_0_a_bits_mask(a_mask), .tl_0_a_bits_data(a_data),
    .tl_0_a_bits_corrupt(1'b0), .tl_0_d_ready(1'b1), .tl_0_d_valid(d_valid),
    .tl_0_d_bits_opcode(d_opcode), .tl_0_d_bits_param(), .tl_0_d_bits_size(),
    .tl_0_d_bits_source(), .tl_0_d_bits_sink(), .tl_0_d_bits_denied(d_denied),
    .tl_0_d_bits_data(d_data), .tl_0_d_bits_corrupt());

  // d_ready is tied high: capture every D beat as it fires.
  reg [63:0] d_q;
  reg        d_seen = 0, d_den = 0;
  always @(posedge clock) if (d_valid) begin d_q <= d_data; d_den <= d_denied; d_seen <= 1; end

  task tl(input [2:0] opcode, input [14:0] addr, input [31:0] wdata, output [31:0] rdata);
    begin
      @(negedge clock);
      d_seen = 0;
      a_valid = 1; a_opcode = opcode; a_address = addr; a_size = 2;
      a_mask = addr[2] ? 8'hF0 : 8'h0F; a_data = {wdata, wdata};
      @(posedge clock); while (!a_ready) @(posedge clock);
      @(negedge clock); a_valid = 0;
      while (!d_seen) @(negedge clock);
      if (d_den) begin $display("FAIL: denied at %h", addr); $finish; end
      rdata = addr[2] ? d_q[63:32] : d_q[31:0];
    end
  endtask
  reg [31:0] r;
  task wr(input [14:0] addr, input [31:0] v); tl(3'd0, addr, v, r); endtask   // PutFullData
  task rd(input [14:0] addr, output [31:0] v); tl(3'd4, addr, 0, v); endtask  // Get

  function parity(input [K-1:0] x); parity = ^x; endfunction

  reg [N-1:0] info;
  reg [1:0]   syms [0:N+M+D-2];
  integer i, nsym, nbits, errs, seed;
  reg [M-1:0] st;
  reg [K-1:0] rv;
  reg [N+M+D:0] got;
  reg [31:0] v;

  task drain;
    begin
      rd(BASE + 15'h00, v);
      while (v[1]) begin
        rd(BASE + 15'h0C, v);
        if (nbits <= N + M + D) got[nbits] = v[0];
        nbits = nbits + 1;
        rd(BASE + 15'h00, v);
      end
    end
  endtask

  initial begin
    seed = 5;
    repeat (5) @(posedge clock);
    reset = 0;

    rd(BASE + 15'h14, v);
    $display("INFO = %h (K=%0d D=%0d RATE=%0d Wm=%0d NORM=%0d MOD=%0d)", v, v[7:0], v[15:8], v[19:16], v[27:20], v[28], v[29]);
    if (v !== {2'b0, 1'b1, 1'b0, 8'd6, 4'd2, 8'd32, 8'd7}) begin $display("FAIL: INFO"); $finish; end

    wr(BASE + 15'h04, 32'h2);   // soft reset
    wr(BASE + 15'h04, 32'h0);   // force_state0 = 0

    // Encode: reg = {state, bit}, sym = (c0 << 1) | c1, then M tail bits, D-1 flush symbols.
    st = 0; nsym = 0;
    for (i = 0; i < N + M; i = i + 1) begin
      if (i < N) info[i] = $random(seed);
      rv = {st, (i < N) ? info[i] : 1'b0};
      syms[nsym] = {parity(rv & G0), parity(rv & G1)};
      st = rv[M-1:0];
      nsym = nsym + 1;
    end
    for (i = 0; i < D - 1; i = i + 1) begin syms[nsym] = 0; nsym = nsym + 1; end
    syms[40] = syms[40] ^ 2'b01;   // isolated channel errors
    syms[120] = syms[120] ^ 2'b10;
    syms[230] = syms[230] ^ 2'b11;

    nbits = 0;
    for (i = 0; i < nsym; i = i + 1) begin
      rd(BASE + 15'h00, v);
      while (!v[0]) begin drain; rd(BASE + 15'h00, v); end
      wr(BASE + 15'h08, syms[i]);
      if ((i % 7) == 0) drain;   // drain only now and then
    end
    rd(BASE + 15'h00, v);
    while (!v[2] || v[1]) begin drain; rd(BASE + 15'h00, v); end
    rd(BASE + 15'h10, v);

    errs = 0;
    for (i = 0; i < N; i = i + 1) if (got[i] !== info[i]) errs = errs + 1;
    $display("symbols=%0d decoded=%0d (expect %0d) bit errors=%0d COUNT=%h",
             nsym, nbits, nsym - D + 1, errs, v);
    if (nbits == nsym - D + 1 && errs == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end

  initial begin #20000000; $display("FAIL: timeout"); $finish; end
endmodule
