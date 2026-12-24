/*
 * Copyright (c) 2024 Ashvin Verma
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

// Second-generation top: the in-place soft-decision core (viterbi_core_ip)
// behind the pinout of the first chip, plus
//   * 3-bit soft input: a doubt for each code bit on uio[3:0] in Mode 0
//     (0 = sure ... 3 = erased; leave them at 0 for hard decisions),
//   * the CCSDS punctured rates on the receive side (vit_depunc),
//   * the growth of the best path metric per symbol on uo_out[7:6], a
//     link-quality and synchronisation signal for the host.
// Receive options are read from uio[7:4] on every clock while the receive path
// is in reset (rst_n low or transmit mode, and two clocks more): uio[6:4] =
// rate code, uio[7] = C2 inverted. The host holds them until ready rises.
// Rate code 7 is the self-test (vit_bist): the chip feeds its own decoder, the
// host only gives the pace (ui_in[0]) and, if it likes, errors (ui_in[2:1])
// and doubts; uo_out[5] = pass, uo_out[3] = fail, uo_out[4] = mismatch.
module tt_um_ashvin_viterbi2 #(
    parameter K = 7,
    parameter ROWS = 33,             // survivor rows: decision depth = ROWS + K - 1 symbols (39). 33 is the
                                     // most a traceback a symbol can read (K = 7: 34 clocks a symbol)
    parameter PACK = 2,              // survivor rows of 56 bits instead of 64 at K = 7 (surv_unit)
    parameter G0_OCT = 'o117,        // CCSDS 171/133 in the core's tap order
    parameter G1_OCT = 'o155,
    parameter PMW = 4                // metric bits, saturating (0: full range, 5 bits at K = 7)
) (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
  localparam DEPTH = ROWS + K - 1;   // decision depth, for the test benches
  wire tx    = ui_in[6];
  wire rst_i = ~rst_n;

  // Receive-path reset: set at once by rst_n or transmit mode, released by
  // clk two rising edges later (as in project.v).
  wire hold_set = rst_i | tx;
  reg [1:0] rx_hold_q;
  always @(posedge clk or posedge hold_set) begin
    if (hold_set) rx_hold_q <= 2'b11;
    else          rx_hold_q <= {rx_hold_q[0], 1'b0};
  end
  wire rx_hold = rx_hold_q[1];

  // Transmit mode as the path-metric memory sees it, a clock after the pin, so
  // that no path leads from the pin into the address decoders. The transmitter
  // leaves reset on that same clock edge and first touches the memory in the
  // cycle after it; back in receive mode the decoder is held for two clocks,
  // so it starts after the memory has returned. A write pulse left over from
  // the other side can land in the first cycle after either change: the
  // decoder's first sweep and the first byte of a frame both write every word
  // without reading it.
  reg tx_q;
  always @(posedge clk) tx_q <= tx;

  // Receive options, taken while the receive path is held.
  reg [2:0] rx_rate;
  reg       rx_g2inv;
  always @(posedge clk) begin
    if (rx_hold) begin
      rx_rate  <= uio_in[6:4];
      rx_g2inv <= uio_in[7];
    end
  end

  wire bist = (rx_rate == 3'd7);
  wire mode = ui_in[7] & ~bist;

  // ---- decoder core ----
  wire       core_valid, core_ready, dec_valid, dec_bit, sym_done;
  wire [1:0] core_sym;
  wire [3:0] core_doubt;
  wire [1:0] sym_cost;

  // The transmitter's Reed-Solomon parity lives in the core's metric memory
  // (K = 7: 32 butterflies, a byte each), which is idle while it transmits.
  localparam TX_MEM = (K == 7);
  wire [4:0] par_cnt;
  wire       par_run;
  wire [7:0] par_rd, par_wr;

  viterbi_core_ip #(.K(K), .ROWS(ROWS), .PACK(PACK), .G0_OCT(G0_OCT), .G1_OCT(G1_OCT), .DOUBTW(2), .PMW(PMW), .LEND(TX_MEM)) u_core (
    .clk(clk), .rst(rx_hold),
    .rx_sym_valid(core_valid), .rx_sym_ready(core_ready),
    .rx_sym(core_sym), .rx_doubt(core_doubt),
    .force_state0(ui_in[3] & ~tx),
    .dec_bit_valid(dec_valid), .dec_bit(dec_bit),
    .sym_cost(sym_cost), .sym_done(sym_done),
    .lend(tx_q), .lend_cnt(par_cnt[K-3:0]), .lend_run(par_run), .lend_wr(par_wr), .lend_rd(par_rd)
  );

  // Metric growth of the symbol before, held for a symbol time.
  reg [1:0] cost_q;
  always @(posedge clk) begin
    if (rx_hold)       cost_q <= 2'd0;
    else if (sym_done) cost_q <= sym_cost;
  end

  // ---- Mode 1: bytes in (4 hard symbols each), bytes out ----
  wire       unp_in_ready, unp_sym_valid, pck_out_valid;
  wire [1:0] unp_sym;
  wire [7:0] pck_out_byte;
  sym_unpacker_4x u_unp (
    .clk(clk), .rst(rx_hold),
    .in_valid(mode & ~tx & ui_in[0]), .in_ready(unp_in_ready), .in_byte(uio_in),
    .rx_sym_valid(unp_sym_valid), .rx_sym_ready(core_ready), .rx_sym(unp_sym)
  );
  bit_packer_8x u_pck (
    .clk(clk), .rst(rx_hold),
    .dec_bit_valid(dec_valid), .dec_bit(dec_bit),
    .out_valid(pck_out_valid), .out_ready(mode & ~tx & ui_in[4]), .out_byte(pck_out_byte)
  );

  // ---- symbol source and depuncturer ----
  wire [1:0] bist_sym;
  wire       bist_err, bist_fail, bist_pass;
  vit_bist #(.K(K), .G0_OCT(G0_OCT), .G1_OCT(G1_OCT)) u_bist (
    .clk(clk), .rst(rx_hold | ~bist), .take(core_valid & core_ready), .flip(ui_in[2:1]),
    .sym(bist_sym), .dec_valid(dec_valid), .dec_bit(dec_bit),
    .err(bist_err), .fail(bist_fail), .pass(bist_pass)
  );

  wire [1:0] raw_sym   = bist ? bist_sym : mode ? unp_sym : ui_in[2:1];
  // Hard bits of Mode 1 enter with a doubt of 1, all alike: then 4-bit metrics decode them exactly as wide
  // ones do. With a doubt of 0 they would saturate at five errors (0.3 % more bit errors).
  wire [3:0] raw_doubt = mode ? 4'b0101 : uio_in[3:0];
  assign core_valid    = tx ? 1'b0 : mode ? unp_sym_valid : ui_in[0];
  vit_depunc #(.DW(2)) u_dep (
    .clk(clk), .rst(rx_hold), .rate(rx_rate), .g2_inv(rx_g2inv),
    .take(core_valid & core_ready),
    .sym_in(raw_sym), .doubt_in(raw_doubt), .sym_out(core_sym), .doubt_out(core_doubt)
  );

  // ---- CCSDS transmitter (as on the first chip) ----
  wire        tx_in_ready, tx_out_valid, tx_out_first, tx_out_single;
  wire [1:0]  tx_out_sym;
  wire        par_shift, par_fresh, par_upd, par_consume, par_busy;
  wire [31:0] par_tap;
  wire [7:0]  par_z, par_top;
  ccsds_tx #(.EXT_PAR(TX_MEM ? 2 : 0)) u_tx (
    .clk(clk), .rst(rst_i | ~tx),
    .rand_en(ui_in[2]), .conv_bypass(ui_in[5]), .rs_en(ui_in[3]), .punc_cfg(uio_in[2:0]),
    .in_valid(ui_in[0]), .in_first(ui_in[1]), .in_byte(uio_in), .in_ready(tx_in_ready),
    .out_valid(tx_out_valid), .out_sym(tx_out_sym), .out_first(tx_out_first),
    .out_single(tx_out_single), .out_ready(ui_in[4]),
    .par_shift(par_shift), .par_fresh(par_fresh), .par_tap(par_tap), .par_top(par_top),
    .par_upd(par_upd), .par_consume(par_consume), .par_z(par_z), .par_busy(par_busy)
  );
  generate
    if (TX_MEM) begin : g_txmem
      rs_par_mem u_par (
        .clk(clk), .rst(rst_i | ~tx),
        .upd(par_upd), .consume(par_consume), .fresh(par_fresh), .z(par_z),
        .top(par_top), .busy(par_busy),
        .m_cnt(par_cnt), .m_run(par_run), .m_rd(par_rd), .m_wr(par_wr)
      );
    end else begin : g_notxmem
      assign par_top = 8'h00; assign par_busy = 1'b0;
      assign par_cnt = 5'd0;  assign par_run  = 1'b0; assign par_wr = 8'h00;
      wire _unused_par = &{par_upd, par_consume, par_z, par_rd, 1'b0};
    end
  endgenerate

  // ---- pins ----
  wire rdy_o     = core_ready   & ~rx_hold;
  wire byte_rdy  = unp_in_ready & ~rx_hold;
  wire busy      = ~byte_rdy | pck_out_valid;
  assign uo_out[0]   = tx ? tx_in_ready   : mode ? byte_rdy      : dec_valid;
  assign uo_out[1]   = tx ? tx_out_valid  : mode ? pck_out_valid : dec_bit;
  assign uo_out[2]   = tx ? tx_out_sym[0] : rdy_o;
  assign uo_out[3]   = tx ? tx_out_sym[1] : mode ? busy          : bist_fail;
  assign uo_out[4]   = tx ? tx_out_first  : mode ? pck_out_valid : bist_err;
  assign uo_out[5]   = tx ? tx_out_single : bist_pass;
  assign uo_out[7:6] = tx ? 2'b00         : cost_q;

  wire read_en   = mode & ~tx & ui_in[5];
  assign uio_out = (mode & ~tx) ? pck_out_byte : 8'h00;
  assign uio_oe  = read_en ? 8'hFF : 8'h00;

  wire _unused = &{ena, par_shift, par_tap, 1'b0};
endmodule

`default_nettype wire
