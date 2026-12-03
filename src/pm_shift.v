`default_nettype none

// Path-metric storage as two shift-register banks (no address decode, no read
// mux tree).
//
// The core sweeps destination states j = 0..S-1 in order. Destination j reads
// predecessors j>>1 and (j>>1) + S/2. If the previous ("old") bank holds state k
// at position k and shifts one place toward position 0 after every odd j, then
// those two predecessors are always at positions 0 and S/2. The current ("new")
// bank shifts each ACS result in at position S-1, so after S writes it holds
// state k at position k, which is the layout the next sweep needs. The banks
// swap roles at COMMIT.
//
// TX_PAR: the CCSDS transmitter and the decoder never run together (the
// decoder is held in reset while the transmitter is on), so bank A doubles as
// the transmitter's Reed-Solomon parity register (see ccsds_tx). Bits 0..3 of
// its S = 64 positions, 256 flops, form one chain that shifts on tx_shift:
// chain place c is bit c/S of position S-1 - c%S, i.e. each bit lane is
// walked in its normal shift direction and its end feeds the next lane. RS
// stage j is chain places 8j..8j+7; its first flop takes in
//     (the bit before it, or 0 if tx_fresh or j = 0) ^ tx_tap[j].
// The decoder sees plain shift registers as long as tx_tap and tx_fresh are 0
// whenever it runs (both come from flops that the transmitter's reset clears),
// and after its own reset it rewrites a bank before reading it, so whatever
// the transmitter leaves behind is never seen.
module pm_shift #(
    parameter int K  = 5,
    parameter int M  = K - 1,
    parameter int S  = 1 << M,
    parameter int Wm = 6,
    parameter bit TX_PAR = 1'b0      // needs S = 64 and Wm >= 4
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          rd_shift,   // old bank: advance one state pair
    input  wire          wr_en,      // new bank: shift wr_pm in
    input  wire [Wm-1:0] wr_pm,
    input  wire          swap_banks,
    output wire [Wm-1:0] rd_pm0,     // metric of predecessor j>>1
    output wire [Wm-1:0] rd_pm1,     // metric of predecessor (j>>1) + S/2

    // Transmitter's parity chain in bank A (TX_PAR only; ignored otherwise)
    input  wire          tx_mode,    // decoder in reset, bank A is the transmitter's
    input  wire          tx_shift,   // shift the chain one place
    input  wire          tx_fresh,   // stages take no bit from the stage before
    input  wire [31:0]   tx_tap,
    output wire [7:0]    tx_top      // last RS stage; bit 7 is the next to leave
);

  logic            old_is_a;
  logic [S*Wm-1:0] bank_a;           // position i at [i*Wm +: Wm]
  logic [Wm-1:0]   bank_b [0:S-1];

  always_ff @(posedge clk) begin
    if (rst)             old_is_a <= 1'b1;
    else if (swap_banks) old_is_a <= ~old_is_a;
  end

  // Next value of bank A: shift toward position 0, wr_pm in at position S-1,
  // plus the transmitter's chain.
  wire [S*Wm-1:0] a_nxt;
  wire            a_tx_shift;
  genvar gi, gw, gb;
  generate
    if (TX_PAR) begin : g_txpar
      if (S != 64 || Wm < 4) begin : g_bad
        initial $fatal(1, "pm_shift: TX_PAR needs S = 64 and Wm >= 4 (S=%0d Wm=%0d)", S, Wm);
      end
      assign a_tx_shift = tx_mode & tx_shift;
      for (gb = 0; gb < 8; gb = gb + 1) begin : g_top
        assign tx_top[gb] = bank_a[(7 - gb)*Wm + 3];
      end
    end else begin : g_notx
      assign a_tx_shift = 1'b0;
      assign tx_top     = 8'h00;
      wire _unused_tx = &{tx_mode, tx_shift, tx_fresh, tx_tap, 1'b0};
    end

    for (gi = 0; gi < S; gi = gi + 1) begin : g_ai
      for (gw = 0; gw < Wm; gw = gw + 1) begin : g_aw
        if (TX_PAR && gw < 4 && (gi % 8) == 7) begin : g_stage
          // first flop of RS stage J
          localparam int J = 8*gw + (S - 1 - gi)/8;
          if (gi == S - 1) begin : g_in
            wire prev;
            if (gw == 0) begin : g_first
              assign prev = 1'b0;
            end else begin : g_link
              assign prev = bank_a[gw - 1];   // position 0 of the lane before
            end
            assign a_nxt[gi*Wm + gw] = tx_mode ? ((prev & ~tx_fresh) ^ tx_tap[J]) : wr_pm[gw];
          end else begin : g_mid
            assign a_nxt[gi*Wm + gw] = (bank_a[(gi + 1)*Wm + gw] & ~tx_fresh) ^ tx_tap[J];
          end
        end else if (gi == S - 1) begin : g_wr
          assign a_nxt[gi*Wm + gw] = wr_pm[gw];
        end else begin : g_sh
          assign a_nxt[gi*Wm + gw] = bank_a[(gi + 1)*Wm + gw];
        end
      end
    end
  endgenerate

  wire shift_a = (old_is_a ? rd_shift : wr_en) | a_tx_shift;
  wire shift_b =  old_is_a ? wr_en    : rd_shift;

  // No reset: the core overrides reads during the first sweep after reset, and
  // every sweep writes all S entries of the new bank before it is read.
`ifdef VITERBI_ICG
  // ASIC (GF180): one integrated clock gate per bank instead of a hold mux in
  // front of every bank bit (2*S*Wm mux2 cells; GF180 has no enable flop).
  // The banks shift on every edge of their gated clock.
  wire clk_a, clk_b;
  gf180mcu_fd_sc_mcu7t5v0__icgtp_1 u_icg_a (.CLK(clk), .E(shift_a), .TE(1'b0), .Q(clk_a));
  gf180mcu_fd_sc_mcu7t5v0__icgtp_1 u_icg_b (.CLK(clk), .E(shift_b), .TE(1'b0), .Q(clk_b));
  always_ff @(posedge clk_a) begin
    bank_a <= a_nxt;
  end
  integer j;
  always_ff @(posedge clk_b) begin
    for (j = 0; j < S - 1; j = j + 1) bank_b[j] <= bank_b[j+1];
    bank_b[S-1] <= wr_pm;
  end
`else
  integer i;
  always_ff @(posedge clk) begin
    if (shift_a) bank_a <= a_nxt;
    if (shift_b) begin
      for (i = 0; i < S - 1; i = i + 1) bank_b[i] <= bank_b[i+1];
      bank_b[S-1] <= wr_pm;
    end
  end
`endif

  assign rd_pm0 = old_is_a ? bank_a[0 +: Wm]          : bank_b[0];
  assign rd_pm1 = old_is_a ? bank_a[(S/2)*Wm +: Wm]   : bank_b[S/2];

endmodule

`default_nettype wire
