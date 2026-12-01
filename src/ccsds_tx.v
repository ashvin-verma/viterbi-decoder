/*
 * CCSDS 131.0-B telemetry transmit path (first cut):
 *   attached sync marker 0x1ACFFC1D (not randomized)
 *   -> pseudo-randomizer h(x) = x^8+x^7+x^5+x^3+1, all-ones seed at each frame
 *   -> K=7 rate-1/2 convolutional encoder, G1 = 171 / G2 = 133 (octal),
 *      G2 output inverted per CCSDS.
 *
 * Byte in, one symbol pair {G1, G2_inv} out per cycle (G1 first in time).
 * Bytes are sent MSB first. The host flags the first byte of each frame with
 * in_first; the four ASM bytes are emitted ahead of it and the randomizer is
 * reseeded. The encoder state runs on across frames (continuous stream).
 *
 * conv_bypass=1 skips the convolutional encoder: out_sym = {bit, 0}, which
 * exposes the ASM/randomizer stream directly.
 */
`default_nettype none

module ccsds_tx (
    input  wire       clk,
    input  wire       rst,
    input  wire       rand_en,
    input  wire       conv_bypass,

    input  wire       in_valid,
    input  wire       in_first,
    input  wire [7:0] in_byte,
    output wire       in_ready,

    output reg        out_valid,
    output reg  [1:0] out_sym,
    output reg        out_first,   // with the first symbol of each ASM
    input  wire       out_ready
);

  localparam [31:0] ASM = 32'h1ACFFC1D;

  // ---- byte source: ASM, then (randomized) host data ----
  reg [7:0] sh;          // byte being serialized, MSB first
  reg [3:0] cnt;         // bits left in sh
  reg [1:0] asm_idx;     // next ASM byte while asm_busy
  reg       asm_busy;    // emitting ASM for a pending first byte
  reg       asm_done;    // ASM sent for the byte now waiting at the input
  reg       first_pend;  // next symbol out is the first of an ASM
  reg [7:0] lfsr;        // randomizer state; its bits are the next output byte

  // Eight steps of the shift-left LFSR (out = s[7], fb = s0^s2^s4^s7)
  function automatic [7:0] lfsr8(input [7:0] s);
    integer k;
    reg [7:0] t;
    begin
      t = s;
      for (k = 0; k < 8; k = k + 1)
        t = {t[6:0], t[0] ^ t[2] ^ t[4] ^ t[7]};
      lfsr8 = t;
    end
  endfunction

  wire start_asm = in_valid && in_first && !asm_done && !asm_busy;
  assign in_ready = (cnt == 0) && !asm_busy && (asm_done || !in_first);

  wire       shift_en = (cnt != 0) && (!out_valid || out_ready);
  wire       bit_now  = sh[7];

  // ---- K=7 encoder ----
  reg [5:0] d;           // d[0] = u(n-1) ... d[5] = u(n-6)
  wire g1 = bit_now ^ d[0] ^ d[1] ^ d[2] ^ d[5];          // 1+D+D^2+D^3+D^6
  wire g2 = ~(bit_now ^ d[1] ^ d[2] ^ d[4] ^ d[5]);       // 1+D^2+D^3+D^5+D^6, inverted

  always @(posedge clk) begin
    if (rst) begin
      sh <= 8'h00; cnt <= 4'd0;
      asm_idx <= 2'd0; asm_busy <= 1'b0; asm_done <= 1'b0; first_pend <= 1'b0;
      lfsr <= 8'hFF;
      d <= 6'd0;
      out_valid <= 1'b0; out_sym <= 2'b00; out_first <= 1'b0;
    end else begin
      // output register
      if (shift_en) begin
        out_valid <= 1'b1;
        out_sym   <= conv_bypass ? {bit_now, 1'b0} : {g1, g2};
        out_first <= first_pend;
        first_pend <= 1'b0;
        if (!conv_bypass) d <= {d[4:0], bit_now};
        sh  <= {sh[6:0], 1'b0};
        cnt <= cnt - 4'd1;
      end else if (out_ready) begin
        out_valid <= 1'b0;
        out_first <= 1'b0;
      end

      // byte loader (only when sh is empty)
      if (cnt == 0) begin
        if (start_asm || asm_busy) begin
          sh  <= ASM[31 - 8*asm_idx -: 8];
          cnt <= 4'd8;
          if (start_asm) first_pend <= 1'b1;
          asm_busy <= (asm_idx != 2'd3);
          asm_idx  <= asm_idx + 2'd1;
          if (asm_idx == 2'd3) begin
            asm_done <= 1'b1;
            lfsr     <= 8'hFF;
          end
        end else if (in_valid && in_ready) begin
          sh  <= in_byte ^ (rand_en ? lfsr : 8'h00);
          cnt <= 4'd8;
          lfsr <= lfsr8(lfsr);
          asm_done <= 1'b0;
        end
      end
    end
  end

endmodule
