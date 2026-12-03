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
module pm_shift #(
    parameter int K  = 5,
    parameter int M  = K - 1,
    parameter int S  = 1 << M,
    parameter int Wm = 6
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          rd_shift,   // old bank: advance one state pair
    input  wire          wr_en,      // new bank: shift wr_pm in
    input  wire [Wm-1:0] wr_pm,
    input  wire          swap_banks,
    output wire [Wm-1:0] rd_pm0,     // metric of predecessor j>>1
    output wire [Wm-1:0] rd_pm1      // metric of predecessor (j>>1) + S/2
);

  logic          old_is_a;
  logic [Wm-1:0] bank_a [0:S-1];
  logic [Wm-1:0] bank_b [0:S-1];

  always_ff @(posedge clk) begin
    if (rst)             old_is_a <= 1'b1;
    else if (swap_banks) old_is_a <= ~old_is_a;
  end

  wire shift_a = old_is_a ? rd_shift : wr_en;
  wire shift_b = old_is_a ? wr_en    : rd_shift;

  // No reset: the core overrides reads during the first sweep after reset, and
  // every sweep writes all S entries of the new bank before it is read.
`ifdef VITERBI_ICG
  // ASIC (GF180): one integrated clock gate per bank instead of a hold mux in
  // front of every bank bit (2*S*Wm mux2 cells; GF180 has no enable flop).
  // The banks shift on every edge of their gated clock.
  wire clk_a, clk_b;
  gf180mcu_fd_sc_mcu7t5v0__icgtp_1 u_icg_a (.CLK(clk), .E(shift_a), .TE(1'b0), .Q(clk_a));
  gf180mcu_fd_sc_mcu7t5v0__icgtp_1 u_icg_b (.CLK(clk), .E(shift_b), .TE(1'b0), .Q(clk_b));
  integer i;
  always_ff @(posedge clk_a) begin
    for (i = 0; i < S - 1; i = i + 1) bank_a[i] <= bank_a[i+1];
    bank_a[S-1] <= wr_pm;
  end
  integer j;
  always_ff @(posedge clk_b) begin
    for (j = 0; j < S - 1; j = j + 1) bank_b[j] <= bank_b[j+1];
    bank_b[S-1] <= wr_pm;
  end
`else
  integer i;
  always_ff @(posedge clk) begin
    if (shift_a) begin
      for (i = 0; i < S - 1; i = i + 1) bank_a[i] <= bank_a[i+1];
      bank_a[S-1] <= wr_pm;
    end
    if (shift_b) begin
      for (i = 0; i < S - 1; i = i + 1) bank_b[i] <= bank_b[i+1];
      bank_b[S-1] <= wr_pm;
    end
  end
`endif

  assign rd_pm0 = old_is_a ? bank_a[0]   : bank_b[0];
  assign rd_pm1 = old_is_a ? bank_a[S/2] : bank_b[S/2];

endmodule

`default_nettype wire
