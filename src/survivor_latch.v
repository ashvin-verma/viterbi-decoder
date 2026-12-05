`default_nettype none

// Survivor memory as a latch array: D rows of S bits.
//
// A latch is about half the area of a flop plus its write-enable mux. Writes
// are made safe without timing analysis on the latch enables:
//   * clr_strobe and wr_strobe come straight from flops and are each high for
//     one whole cycle (clr_strobe in the cycle before wr_strobe).
//   * The row select is the decoded row pointer, and each row's enable is one
//     gate on a strobe and its select. The core moves the pointer once per
//     symbol, after it has accepted the symbol and the traceback of the one
//     before is over: at least a cycle after wr_strobe has fallen and at
//     least a cycle before clr_strobe rises. The decode is settled whenever a
//     strobe is high or changing, and while the decode is changing both
//     strobes are low, which holds every enable off whatever the decode does.
//     (The only other move is ptr_bad below, which puts a pointer that names
//     no row back on row 0; without an upset the pointer always names a row.)
//   * The core keeps surv_row stable for at least one cycle before the
//     strobes rise and after they fall.
//
// Three ways to build a bit, all with the same contents after a write:
//   * default: a transparent latch (latq_1 on GF180, 43.9 um2; LDCE on the
//     FPGA). clr_strobe is unused.
//   * VITERBI_MUXLATCH (GF180): a mux2_2 with its output fed back to input 0,
//     32.9 um2. Inside the cell that is two clocked inverters on one node and
//     an output inverter, i.e. a static latch that is transparent while S is
//     high. Written like the library latch; clr_strobe is unused. (mux2_1 is
//     the same circuit with smaller transistors, 28.5 um2, but the PDK keeps
//     it out of place and route: drc_exclude.cells.)
//   * VITERBI_SRLATCH (GF180): a set-reset latch out of nand2_1 + oai21_1,
//     28.5 um2. A row is written in two steps: clr_strobe presets it, then
//     wr_strobe pulls down the bits whose data is 0.
module survivor_latch #(
    parameter int K = 5,
    parameter int M = K - 1,
    parameter int S = 1 << M,
    parameter int D = 24,
    parameter int TIME_W = (D > 1) ? $clog2(D) : 1
) (
    input  wire              clk,
    input  wire              rst,
    input  wire              advance,    // move to the next row (between writes)
    input  wire              clr_strobe, // preset the current row (SR latches only)
    input  wire              wr_strobe,  // write surv_row into the current row
    input  wire [S-1:0]      surv_row,
    output logic [TIME_W-1:0] wr_ptr,    // binary index of the current row
    input  wire [TIME_W-1:0] rd_time,
    input  wire [M-1:0]      rd_state,
    output wire              surv_bit
);

  // wr_ptr only ever holds 0..D-1. Where D is not a power of two, an upset can
  // leave it on a value that is no row. The traceback would then never find
  // its oldest row (it walks the ring until the step back lands on wr_ptr),
  // stay busy for good, and with that keep the core from moving the pointer.
  // So such a value goes back to row 0 at once, whatever else is going on;
  // D symbols later every row has been written again.
  wire ptr_bad = (wr_ptr > TIME_W'(D - 1));

  always_ff @(posedge clk) begin
    if (rst || ptr_bad) wr_ptr <= '0;
    else if (advance)   wr_ptr <= (wr_ptr == TIME_W'(D - 1)) ? '0 : wr_ptr + 1'b1;
  end

  wire [D-1:0] row_sel = D'(1) << wr_ptr;

  // Row r occupies bits [r*S +: S]; since S is a power of two, the bit for
  // (time, state) sits at index {time, state}.
  wire [D*S-1:0] rows;

  genvar r;
  generate
    for (r = 0; r < D; r = r + 1) begin : g_row
`ifdef VITERBI_SRLATCH
      // Per bit:  x = !((en_n | surv_row) & q)
      //           q = !(clr_n & x)                 the stored bit
      // Idle (clr_n = en_n = 1): x = !q, q = !x, the pair holds.
      // clr_n low forces q = 1 (and x = 0). en_n low then raises x where
      // surv_row is 0, which pulls q to 0; where surv_row is 1 nothing moves.
      // A stored bit can only change while one of the two strobes is active,
      // and surv_row is stable for the whole of both, so there is no data
      // glitch to capture. If the strobes overlap at the hand-over edge, q
      // stays 1 during the overlap and falls when clr_n is released.
      wire clr_n, en_n;
      gf180mcu_fd_sc_mcu7t5v0__nand2_1 u_clr (.A1(clr_strobe), .A2(row_sel[r]), .ZN(clr_n));
      gf180mcu_fd_sc_mcu7t5v0__nand2_1 u_en  (.A1(wr_strobe),  .A2(row_sel[r]), .ZN(en_n));
      wire [S-1:0] x, q;
      genvar b;
      for (b = 0; b < S; b = b + 1) begin : g_bit
        gf180mcu_fd_sc_mcu7t5v0__oai21_1 u_x (.A1(en_n), .A2(surv_row[b]), .B(q[b]), .ZN(x[b]));
        gf180mcu_fd_sc_mcu7t5v0__nand2_1 u_q (.A1(clr_n), .A2(x[b]), .ZN(q[b]));
      end
`elsif VITERBI_MUXLATCH
      // en is one gate on the strobe and the row select, as above. While en
      // is low, Z holds itself through I0 and surv_row has no path to the
      // stored node; surv_row is stable for the whole of the enable pulse.
      wire en;
      gf180mcu_fd_sc_mcu7t5v0__and2_1 u_en (.A1(wr_strobe), .A2(row_sel[r]), .Z(en));
      wire [S-1:0] q;
      genvar b;
      for (b = 0; b < S; b = b + 1) begin : g_bit
        gf180mcu_fd_sc_mcu7t5v0__mux2_2 u_l (.I0(q[b]), .I1(surv_row[b]), .S(en), .Z(q[b]));
      end
`else
      wire en = wr_strobe & row_sel[r];
      logic [S-1:0] q;
      always_latch begin
        if (en) q = surv_row;
      end
`endif
      assign rows[r*S +: S] = q;
    end
  endgenerate

  // Read the bit at (rd_time, rd_state) as AND-OR with one-hot selects:
  // per row, AND the S latches with the decoded state and OR them; then pick
  // the row the same way. Same function as rows[{rd_time, rd_state}], but on
  // GF180 the 2048:1 mux tree costs ~26 um2 per stored bit and this ~15.
  wire [S-1:0] st_oh = S'(1) << rd_state;
  wire [D-1:0] t_oh  = D'(1) << rd_time;
  wire [D-1:0] row_out;

  genvar rr;
  generate
    for (rr = 0; rr < D; rr = rr + 1) begin : g_rd
      assign row_out[rr] = |(rows[rr*S +: S] & st_oh);
    end
  endgenerate

  assign surv_bit = |(row_out & t_oh);

`ifndef VITERBI_SRLATCH
  wire _unused_clr = clr_strobe;
`endif

endmodule

`default_nettype wire
