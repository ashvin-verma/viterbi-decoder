`default_nettype none

// Survivor memory as a latch array: D rows of S bits.
//
// A latch is about half the area of a flop plus its write-enable mux. Writes
// are made safe without timing analysis on the latch enables:
//   * wr_strobe comes straight from a flop and is high for one whole cycle.
//   * The row select is a one-hot ring (one flop per row), so each row's
//     enable is a single AND of two flop outputs: no decoder glitches.
//   * The core keeps surv_row and the ring stable for at least one cycle
//     before the strobe rises and after it falls.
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
    input  wire              wr_strobe,  // write surv_row into the current row
    input  wire [S-1:0]      surv_row,
    output logic [TIME_W-1:0] wr_ptr,    // binary index of the current row
    input  wire [TIME_W-1:0] rd_time,
    input  wire [M-1:0]      rd_state,
    output wire              surv_bit
);

  logic [D-1:0] row_sel;  // one-hot copy of wr_ptr

  always_ff @(posedge clk) begin
    if (rst) begin
      wr_ptr  <= '0;
      row_sel <= D'(1);
    end else if (advance) begin
      wr_ptr  <= (wr_ptr == TIME_W'(D - 1)) ? '0 : wr_ptr + 1'b1;
      row_sel <= {row_sel[D-2:0], row_sel[D-1]};
    end
  end

  // Row r occupies bits [r*S +: S]; since S is a power of two, the bit for
  // (time, state) sits at index {time, state}.
  wire [D*S-1:0] rows;

  genvar r;
  generate
    for (r = 0; r < D; r = r + 1) begin : g_row
      wire en = wr_strobe & row_sel[r];
      logic [S-1:0] q;
      always_latch begin
        if (en) q = surv_row;
      end
      assign rows[r*S +: S] = q;
    end
  endgenerate

  assign surv_bit = rows[{rd_time, rd_state}];

endmodule

`default_nettype wire
