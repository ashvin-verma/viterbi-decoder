//==============================================================================
// expected_bits: Computes expected convolutional code symbols (rate 1/RATE)
//==============================================================================
// Given predecessor state and input bit, computes the RATE-bit symbol that
// the convolutional encoder would output.
//
// Convention: bit 0 = newest input, bits [M:1] = state (oldest at MSB)
// Generator polynomials use direct octal notation where tap i maps to bit i
//   Example: G0_OCT='o23 means taps at bits 0,1,4 (octal 23 = binary 10011)
//
// Polynomials: either the legacy G0_OCT/G1_OCT/G2_OCT (rate 1/2 and 1/3), or
// G_OCT_VEC for any RATE up to 8: entry i at G_OCT_VEC[32*i +: 32]. The vector
// is used whenever it is non-zero.
//
// Symbol bit order (legacy layout, extended): G0 -> bit 1, G1 -> bit 0,
// Gi -> bit i for i >= 2.
//==============================================================================

module expected_bits #(
    parameter K = 5,
    parameter M = K - 1,
    parameter RATE = 2,
    parameter G0_OCT = 'o23,
    parameter G1_OCT = 'o35,
    parameter G2_OCT = 'o0,
    parameter [8*32-1:0] G_OCT_VEC = '0
) (
    input [M-1:0] pred, // previous state, m bits
    input b,
    output [RATE-1:0] expected
);

  // Register: reg[0]=b (newest input at LSB), reg[K-1:1]=pred (state bits)
  // This matches the C golden: reg = (b & 1) | (pred << 1)
  wire [K-1:0] reg_vec = {pred, b};

  genvar i;
  generate
    for (i = 0; i < RATE; i = i + 1) begin : gen_out
      localparam [31:0] G = (G_OCT_VEC != 0) ? G_OCT_VEC[32*i +: 32]
                          : (i == 0) ? G0_OCT : (i == 1) ? G1_OCT : (i == 2) ? G2_OCT : 0;
      localparam integer BIT = (i == 0) ? 1 : (i == 1) ? 0 : i;
      localparam [K-1:0] MASK = G[K-1:0];
      assign expected[BIT] = ^(reg_vec & MASK);
    end
  endgenerate

endmodule
