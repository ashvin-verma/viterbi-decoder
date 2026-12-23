`default_nettype none

// Self-test source and checker for the decoder: a PRBS-15 bit stream
// (b(n) = b(n-14) ^ b(n-15)) through a convolutional encoder to the decoder,
// and the decoded bits checked against the same recurrence. The checker needs
// no copy of the source and no delay line: it predicts each decoded bit from
// the 15 before it, so a wrong decoded bit shows up three times (itself and
// its two taps).
//
// The host can flip code bits on their way to the decoder (flip) to see errors
// being corrected, or leave them alone: then clock and reset are all the chip
// needs to show `pass`, which rises after 1023 decoded bits without a
// mismatch and stays until the first one.
module vit_bist #(
    parameter int K      = 7,
    parameter int G0_OCT = 'o117,
    parameter int G1_OCT = 'o155
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       take,        // the decoder takes a symbol
    input  wire [1:0] flip,        // channel errors from the host, {c0, c1}
    output wire [1:0] sym,         // {c0, c1}
    input  wire       dec_valid,
    input  wire       dec_bit,
    output reg        err,         // this decoded bit broke the recurrence (with dec_valid, a clock late)
    output reg        fail,        // some bit did, since reset
    output wire       pass
);
  localparam int M = K - 1;

  reg  [14:0]  src;                 // src[0] = newest bit
  reg  [M-1:0] enc;                 // enc[0] = newest bit
  wire         b   = src[13] ^ src[14];
  wire [K-1:0] vec = {enc, b};
  assign sym = {^(vec & K'(G0_OCT)), ^(vec & K'(G1_OCT))} ^ flip;

  always @(posedge clk) begin
    if (rst) begin
      src <= 15'h7fff; enc <= '0;
    end else if (take) begin
      src <= {src[13:0], b};
      enc <= {enc[M-2:0], b};
    end
  end

  reg [14:0] chk;
  reg [9:0]  cnt;                   // decoded bits seen, stops at 1023
  wire       checked = (cnt >= 10'd15);
  wire       bad     = dec_valid & checked & (dec_bit != (chk[13] ^ chk[14]));
  always @(posedge clk) begin
    if (rst) begin
      cnt <= 10'd0; err <= 1'b0; fail <= 1'b0;
    end else begin
      err <= bad;
      if (bad) fail <= 1'b1;
      if (dec_valid && cnt != 10'd1023) cnt <= cnt + 10'd1;
    end
    if (dec_valid) chk <= {chk[13:0], dec_bit};
  end
  assign pass = (cnt == 10'd1023) & ~fail;
endmodule

`default_nettype wire
