`default_nettype none

// Depuncturer for the CCSDS punctured codes (131.0-B table 3-1), and the
// option to undo the G2 inversion of the rate-1/2 code.
//
// Per bit time the transmitter sends both channel symbols, {C1, C2}, or one of
// them (see ccsds_tx). The receiver gets the same on sym_in: both, or the one
// symbol in sym_in[1] (with its doubt in doubt_in[3:2]). The symbol that was
// not sent goes to the decoder as an erasure, which costs nothing whatever the
// decoder expects there.
//
// The pattern runs from reset, one step per symbol taken. A receiver that
// does not know the phase tries them: there are as many as the pattern is
// long, and the decoder's metric growth (sym_cost) shows which one is right.
module vit_depunc #(
    parameter int DW = 2
) (
    input  wire            clk,
    input  wire            rst,
    input  wire [2:0]      rate,      // 0 = 1/2, 1 = 2/3, 2 = 3/4, 3 = 5/6, 4 = 7/8
    input  wire            g2_inv,    // C2 arrives inverted (CCSDS rate 1/2)
    input  wire            take,      // a symbol is being taken
    input  wire [1:0]      sym_in,
    input  wire [2*DW-1:0] doubt_in,
    output wire [1:0]      sym_out,   // {C1, C2}
    output wire [2*DW-1:0] doubt_out
);
  reg  [2:0] ph;
  reg  [1:0] pmask;                   // {C1 sent, C2 sent}
  reg  [2:0] plast;
  always @* begin
    pmask = 2'b11; plast = 3'd0;
    case (rate)
      3'd1: begin plast = 3'd1; pmask = (ph == 3'd0) ? 2'b11 : 2'b01; end
      3'd2: begin plast = 3'd2;
        case (ph) 3'd0: pmask = 2'b11; 3'd1: pmask = 2'b01; default: pmask = 2'b10; endcase end
      3'd3: begin plast = 3'd4;
        case (ph) 3'd0: pmask = 2'b11; 3'd1, 3'd3: pmask = 2'b01; default: pmask = 2'b10; endcase end
      3'd4: begin plast = 3'd6;
        case (ph) 3'd0: pmask = 2'b11; 3'd4, 3'd6: pmask = 2'b10; default: pmask = 2'b01; endcase end
      default: ;
    endcase
  end
  always @(posedge clk) begin
    if (rst)       ph <= 3'd0;
    else if (take) ph <= (ph >= plast) ? 3'd0 : ph + 3'd1;
  end

  wire both = (pmask == 2'b11);
  assign sym_out[1] = sym_in[1];
  assign sym_out[0] = (both ? sym_in[0] : sym_in[1]) ^ g2_inv;
  assign doubt_out[DW +: DW] = pmask[1] ? doubt_in[DW +: DW] : {DW{1'b1}};
  assign doubt_out[0  +: DW] = both ? doubt_in[0 +: DW] : pmask[0] ? doubt_in[DW +: DW] : {DW{1'b1}};
endmodule

`default_nettype wire
