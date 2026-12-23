/*
 * Copyright (c) 2024 Your Name
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_ashvin_viterbi #(
    parameter K = 7,
    parameter D_TB = 32,
    parameter RATE = 2,
    // Generators in the core's tap order: bit i of G = input i symbols ago
    // (bit 0 = newest; see expected_bits.v). CCSDS/NASA 171/133, which number
    // the taps from the newest input at the MSB, are therefore written
    // bit-reversed here: 'o117 = CCSDS G1 (171), 'o155 = CCSDS G2 (133), the
    // same masks as libfec's V27POLYB/A (0x4f/0x6d). With 'o171/'o133 the
    // core decodes the time-reversed code, not what ccsds_tx (or any CCSDS
    // transmitter) sends.
    parameter G0_OCT = 'o117,
    parameter G1_OCT = 'o155,
    parameter G2_OCT = 'o0,
    // Rate 1/RATE beyond 1/3: polynomial i at G_OCT_VEC[32*i +: 32] (core only;
    // the TT pinout and Mode 1 unpackers support RATE 2 and 3).
    parameter [8*32-1:0] G_OCT_VEC = '0
) (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
`ifdef VITERBI_DBG
    // FPGA-only debug taps for trellis capture (absent in the TT build)
    , output wire         dbg_sweep
    , output wire [K-2:0] dbg_idx
    , output wire [7:0]   dbg_pm
    , output wire         dbg_surv
    , output wire         dbg_commit
    , output wire [K-2:0] dbg_best
`endif
);

  // ---------------------------------------------------------------
  // Mode select: ui_in[7]
  //   0 = raw symbol streaming  (backward-compatible)
  //   1 = UART byte batch mode  (sym_unpacker_4x + bit_packer_8x)
  // ---------------------------------------------------------------
  wire mode = ui_in[7];

  // ui_in[6] = 1 selects the CCSDS transmitter (ccsds_tx). The receive path
  // (decoder core, Mode 1 unpacker and packer) is held in reset meanwhile: on
  // the K=7 build the transmitter keeps its Reed-Solomon parity in one of the
  // decoder's path-metric banks (pm_shift), so a decode does not carry on
  // across transmit mode; it starts afresh, as after rst_n.
  wire tx = ui_in[6];

  // Reset (active-high for internal modules)
  wire rst_i = ~rst_n;

  // Receive-path reset: rst_n and transmit mode (ui_in[6]). Both are pins that
  // may change at any time relative to clk, and the core's control flops have
  // an asynchronous reset, so the hold is set by either one at once but
  // released by clk: rx_hold falls after the second rising clock edge that
  // finds rst_n high and ui_in[6] low. The core's reset release is then timed
  // against clk (recovery/removal from these two flops are checked by STA),
  // rather than reaching its ~70 async flops through the reset buffer tree up
  // to ~20 ns apart, and the synchronously reset parts (unpacker, packer,
  // write pointer) get at least two edges of reset, also for a pulse shorter
  // than a clock. While the hold lasts the host is shown "not ready"
  // (rx_sym_ready, Mode 1 byte_in_ready), so it offers nothing to a receive
  // path that would drop it.
  //
  // The transmitter (ccsds_tx) keeps its own reset, rst_n | ~ui_in[6].
  wire hold_set = rst_i | tx;
  reg [1:0] rx_hold_q;
  always @(posedge clk or posedge hold_set) begin
    if (hold_set) rx_hold_q <= 2'b11;
    else          rx_hold_q <= {rx_hold_q[0], 1'b0};
  end
  wire rx_hold = rx_hold_q[1];
  wire rx_rst  = rx_hold;

  // ---------------------------------------------------------------
  // Internal signals for Viterbi core
  // ---------------------------------------------------------------
  logic              rx_sym_valid_i;
  logic              rx_sym_ready_i;
  logic [RATE-1:0]   rx_sym_i;
  logic        dec_bit_valid_i;
  logic        dec_bit_i;
  logic        force_state0_i;

  // Smallest path-metric width with 2^Wm > RATE*K (see acs_core)
  function automatic integer min_wm(input integer k, input integer rate);
    integer w;
    begin
      min_wm = 1;
      for (w = 1; w < 16; w = w + 1)
        if ((1 << w) <= rate * k) min_wm = w + 1;
    end
  endfunction
`ifdef VITERBI_DBG
  // One bit more with the debug taps: that leaves room for a start-up marker
  // metric on the states not yet reachable, so the captured trellis shows
  // them apart from real paths and dbg_best is right from the first symbol.
  // Decoded bits do not depend on it.
  localparam integer WM = min_wm(K, RATE) + 1;
`else
  localparam integer WM = min_wm(K, RATE);
`endif

`ifdef VITERBI_DBG
  wire [WM-1:0] dbg_pm_core;
  assign dbg_pm = 8'(dbg_pm_core);  // metrics less the previous symbol's minimum, zero-extended
`endif

  // RS parity chain between ccsds_tx and the bank that holds it. The bank is
  // big enough at K=7 (64 states); smaller builds keep the chain in ccsds_tx.
  localparam TX_PAR = (K == 7) && (WM >= 4);
  wire        tx_par_shift, tx_par_fresh;
  wire [31:0] tx_par_tap;
  wire [7:0]  tx_par_top;

  // ---------------------------------------------------------------
  // Viterbi core instance (shared by both modes)
  // ---------------------------------------------------------------
  tt_um_viterbi_core #(
    .K(K),
    .D(D_TB),
    .Wm(WM),
    .G_OCT_VEC(G_OCT_VEC),
    .RATE(RATE),
    .G0_OCT(G0_OCT),
    .G1_OCT(G1_OCT),
    .G2_OCT(G2_OCT),
    .TX_PAR(TX_PAR)
  ) viterbi_core_inst (
    .clk           (clk),
    .rst           (rx_rst),
    .rx_sym_valid  (rx_sym_valid_i),
    .rx_sym_ready  (rx_sym_ready_i),
    .rx_sym        (rx_sym_i),
    .dec_bit_valid (dec_bit_valid_i),
    .dec_bit       (dec_bit_i),
    .force_state0  (force_state0_i),
    .tx_mode       (tx),
    .par_shift     (tx_par_shift),
    .par_fresh     (tx_par_fresh),
    .par_tap       (tx_par_tap),
    .par_top       (tx_par_top)
`ifdef VITERBI_DBG
    , .dbg_sweep (dbg_sweep), .dbg_idx (dbg_idx), .dbg_pm (dbg_pm_core)
    , .dbg_surv  (dbg_surv),  .dbg_commit (dbg_commit), .dbg_best (dbg_best)
`else
    , .dbg_sweep (), .dbg_idx (), .dbg_pm (), .dbg_surv (), .dbg_commit (), .dbg_best ()
`endif
  );

  // ---------------------------------------------------------------
  // Mode 1: Symbol unpacker
  //   RATE=2: sym_unpacker_4x  (byte -> 4 x 2-bit symbols)
  //   RATE=3: sym_unpacker_2x3 (byte -> 2 x 3-bit symbols)
  // ---------------------------------------------------------------
  wire             unp_in_valid;
  wire             unp_in_ready;
  wire [7:0]       unp_in_byte;
  wire             unp_rx_sym_valid;
  wire [RATE-1:0]  unp_rx_sym;

  generate
    if (RATE == 3) begin : gen_unp_r3
      sym_unpacker_2x3 sym_unpacker_inst (
        .clk          (clk),
        .rst          (rx_rst),
        .in_valid     (unp_in_valid),
        .in_ready     (unp_in_ready),
        .in_byte      (unp_in_byte),
        .rx_sym_valid (unp_rx_sym_valid),
        .rx_sym_ready (rx_sym_ready_i),
        .rx_sym       (unp_rx_sym)
      );
    end else begin : gen_unp_r2
      sym_unpacker_4x sym_unpacker_inst (
        .clk          (clk),
        .rst          (rx_rst),
        .in_valid     (unp_in_valid),
        .in_ready     (unp_in_ready),
        .in_byte      (unp_in_byte),
        .rx_sym_valid (unp_rx_sym_valid),
        .rx_sym_ready (rx_sym_ready_i),
        .rx_sym       (unp_rx_sym)
      );
    end
  endgenerate

  // ---------------------------------------------------------------
  // Mode 1: bit_packer_8x  (8 decoded bits -> byte)
  // ---------------------------------------------------------------
  wire        pck_out_valid;
  wire        pck_out_ready;
  wire [7:0]  pck_out_byte;

  bit_packer_8x bit_packer_inst (
    .clk           (clk),
    .rst           (rx_rst),
    .dec_bit_valid (dec_bit_valid_i),
    .dec_bit       (dec_bit_i),
    .out_valid     (pck_out_valid),
    .out_ready     (pck_out_ready),
    .out_byte      (pck_out_byte)
  );

  // ---------------------------------------------------------------
  // Mode 1 input mapping
  //   uio_in[7:0]  = input byte (4 packed 2-bit symbols)
  //   ui_in[0]     = byte_valid
  //   ui_in[3]     = force_state0 (tail termination)
  //   ui_in[4]     = read_ack
  //   ui_in[5]     = read_en: drive the output byte onto uio (see below)
  // ---------------------------------------------------------------
  assign unp_in_valid = (mode && !tx) ? ui_in[0] : 1'b0;
  assign unp_in_byte  = mode ? uio_in[7:0] : 8'b0;
  assign pck_out_ready = (mode && !tx) ? ui_in[4] : 1'b0;

  // ---------------------------------------------------------------
  // Busy / Done indicators for Mode 1
  //   busy = unpacker has data OR packer has not yet produced output
  //   done = packer output is valid (byte ready to read)
  // ---------------------------------------------------------------
  // The readies as the host sees them: low while the receive path is held
  // (in reset, the unpacker and the core would both show "ready").
  wire rx_sym_ready_o = rx_sym_ready_i & ~rx_hold;
  wire unp_in_ready_o = unp_in_ready   & ~rx_hold;

  wire batch_busy = ~unp_in_ready_o | pck_out_valid;
  wire batch_done = pck_out_valid;

  // ---------------------------------------------------------------
  // Mux core inputs based on mode
  // ---------------------------------------------------------------
  // Mode 0: raw streaming from ui_in
  // Mode 1: from sym_unpacker (4x for RATE=2, 2x3 for RATE=3)
  assign rx_sym_valid_i = tx ? 1'b0 : mode ? unp_rx_sym_valid : ui_in[0];
  assign rx_sym_i       = mode ? unp_rx_sym       : ui_in[RATE:1];
  assign force_state0_i = ui_in[3] && !tx; // same pin in modes 0 and 1

  // ---------------------------------------------------------------
  // Output mux
  // ---------------------------------------------------------------
  // Mode 0 outputs (backward compatible):
  //   uo_out[0] = dec_bit_valid
  //   uo_out[1] = dec_bit
  //   uo_out[2] = rx_sym_ready
  //   uo_out[7:3] = 0
  //
  // Mode 1 outputs:
  //   uo_out[0] = byte_in_ready  (unpacker ready for next byte)
  //   uo_out[1] = byte_out_valid (packer has output byte)
  //   uo_out[2] = rx_sym_ready   (still visible)
  //   uo_out[3] = busy
  //   uo_out[4] = done
  //   uo_out[7:5] = 0

  // ---------------------------------------------------------------
  // CCSDS transmit mode (ui_in[6] = 1)
  //   uio_in[7:0] = data byte (uio is all inputs in this mode)
  //   ui_in[0] = byte_valid   ui_in[1] = first byte of frame (ASM first)
  //   ui_in[2] = randomizer on   ui_in[4] = symbol out_ready
  //   ui_in[5] = bypass convolutional encoder
  //   ui_in[3] = Reed-Solomon (255,223) on: 223-byte frames, 32 parity bytes added
  //   uio_in[2:0] while ui_in[6] is low = conv code rate: 0 1/2, 1 2/3, 2 3/4,
  //     3 5/6, 4 7/8 (punctured, CCSDS 131.0-B table 3-1)
  //   uo_out[5] = only one channel symbol this bit time (punctured), in uo_out[3]
  //   uo_out[0] = byte_in_ready  uo_out[1] = sym_valid
  //   uo_out[3:2] = {G1, G2 inverted}  uo_out[4] = first symbol of an ASM
  // ---------------------------------------------------------------
  wire       tx_in_ready, tx_out_valid, tx_out_first, tx_out_single;
  wire [1:0] tx_out_sym;

  ccsds_tx #(.EXT_PAR(TX_PAR)) ccsds_tx_inst (
    .clk         (clk),
    .rst         (rst_i | ~tx),
    .rand_en     (ui_in[2]),
    .conv_bypass (ui_in[5]),
    .rs_en       (ui_in[3]),
    .punc_cfg    (uio_in[2:0]),
    .in_valid    (ui_in[0]),
    .in_first    (ui_in[1]),
    .in_byte     (uio_in),
    .in_ready    (tx_in_ready),
    .out_valid   (tx_out_valid),
    .out_sym     (tx_out_sym),
    .out_first   (tx_out_first),
    .out_single  (tx_out_single),
    .out_ready   (ui_in[4]),
    .par_shift   (tx_par_shift),
    .par_fresh   (tx_par_fresh),
    .par_tap     (tx_par_tap),
    .par_top     (tx_par_top),
    .par_upd     (),
    .par_consume (),
    .par_z       (),
    .par_busy    (1'b0)
  );

  assign uo_out[0] = tx ? tx_in_ready    : mode ? unp_in_ready_o : dec_bit_valid_i;
  assign uo_out[1] = tx ? tx_out_valid   : mode ? pck_out_valid : dec_bit_i;
  assign uo_out[2] = tx ? tx_out_sym[0]  : rx_sym_ready_o;
  assign uo_out[3] = tx ? tx_out_sym[1]  : mode ? batch_busy    : 1'b0;
  assign uo_out[4] = tx ? tx_out_first   : mode ? batch_done    : 1'b0;
  assign uo_out[5]   = tx ? tx_out_single  : 1'b0;
  assign uo_out[7:6] = 2'b0;

  // ---------------------------------------------------------------
  // Bidirectional I/O
  // ---------------------------------------------------------------
  // Mode 0: uio unused (all inputs)
  // Mode 1: uio is half-duplex. It carries input bytes (all inputs) until the
  // host raises read_en (ui_in[5]); then the chip drives the packed output
  // byte. On silicon the pads can't do both at once: with uio_oe stuck high
  // the input bytes would never reach uio_in. Hosts that see uio_out directly
  // (the FPGA bridge) can ignore read_en. In TX mode uio stays an input
  // (data bytes; the rate code while TX is off needs read_en low).
  wire   read_en = mode && !tx && ui_in[5];
  assign uio_out = (mode && !tx) ? pck_out_byte : 8'h00;
  assign uio_oe  = read_en       ? 8'hFF        : 8'h00;

  // ---------------------------------------------------------------
  // Unused signals
  // ---------------------------------------------------------------
  wire _unused = &{ena, 1'b0};

endmodule
