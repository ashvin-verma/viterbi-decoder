`default_nettype none

// Reed-Solomon parity of the CCSDS transmitter, kept in a byte memory instead
// of a 256-flop shift chain (ccsds_tx with EXT_PAR = 2). The memory is the
// decoder's path-metric memory, which is idle while the transmitter runs: 32
// of its butterflies hold a byte each (see viterbi_core_ip, LEND).
//
// The encoder step for a data byte with feedback symbol z is
//     P[j] <= P[j-1] ^ g[j]*z   (P[-1] = 0),   j = 0..31.
// Nothing is moved: P[j] is slot (j + base) mod 32, and base goes down by one
// per byte. Slot n then gets g[j]*z added with j = n - base, and the slot
// that held P[31] takes g[0]*z alone. That is one read and one write per slot,
// 32 slots a clock apart, the same rhythm as the decoder's sweep. A parity
// byte going out only moves base.
//
// g[j]*z in the dual basis: bit b is the parity of T[j] & z stepped 7-b times
// through the field's LFSR (the bit-serial encoder in ccsds_tx does the same
// steps one clock at a time; T_MASK and the LFSR are copied from there).
module rs_par_mem (
    input  wire       clk,
    input  wire       rst,       // the transmitter's reset
    input  wire       upd,       // fold z in (a data byte was taken)
    input  wire       consume,   // top was sent as a parity byte: move on
    input  wire       fresh,     // with upd: the parity reads as zero
    input  wire [7:0] z,
    output wire [7:0] top,       // P[31], valid while not busy
    output wire       busy,

    output wire [4:0] m_cnt,     // slot read in this cycle
    output wire       m_run,     // write m_wr to it in the next one
    input  wire [7:0] m_rd,
    output wire [7:0] m_wr
);
  localparam [8*32-1:0] T_MASK = {
    8'h6a, 8'h30, 8'hac, 8'hb1, 8'he3, 8'hc6, 8'h68, 8'hd3,
    8'hbc, 8'hc9, 8'h08, 8'hff, 8'hac, 8'hee, 8'hd5, 8'h62,
    8'hd5, 8'hee, 8'hac, 8'hff, 8'h08, 8'hc9, 8'hbc, 8'hd3,
    8'h68, 8'hc6, 8'he3, 8'hb1, 8'hac, 8'h30, 8'h6a, 8'h80};  // stage 31 ... 0

  reg [4:0] base, n;
  reg       run, settle, fresh_q;
  reg [7:0] z_q, wr_q;

  wire [4:0] j = n - base;
  wire [7:0] t = T_MASK[8*j +: 8];

  // z stepped 0..7 times
  wire [7:0] mul;
  wire [7:0] zs [0:7];
  assign zs[0] = z_q;
  genvar k, b;
  generate
    for (k = 1; k < 8; k = k + 1) begin : g_step
      assign zs[k] = {zs[k-1][6:0], zs[k-1][7] ^ zs[k-1][6] ^ zs[k-1][4] ^ zs[k-1][0]};
    end
    for (b = 0; b < 8; b = b + 1) begin : g_mul
      assign mul[b] = ^(zs[7-b] & t);
    end
  endgenerate

  always @(posedge clk) begin
    if (rst) begin
      base <= 5'd0; n <= 5'd0; run <= 1'b0; settle <= 1'b1; fresh_q <= 1'b0;
    end else begin
      settle <= 1'b0;
      if (run) begin
        n <= n + 5'd1;
        if (n == 5'd31) begin run <= 1'b0; settle <= 1'b1; end
      end else if (upd) begin
        base <= base - 5'd1; n <= 5'd0; run <= 1'b1; fresh_q <= fresh;
      end else if (consume) begin
        base <= base - 5'd1; settle <= 1'b1;
      end
    end
  end
  always @(posedge clk) begin
    if (upd && !run) z_q <= z;
    wr_q <= ((j == 5'd0) || fresh_q) ? mul : (m_rd ^ mul);
  end

  assign m_cnt = run ? n : (base - 5'd1);    // parked on P[31]
  assign m_run = run;
  assign m_wr  = wr_q;
  assign top   = m_rd;
  assign busy  = run | settle;
endmodule

`default_nettype wire
