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
 *
 * rs_en=1 adds the CCSDS Reed-Solomon (255,223) outer code (E=16, interleave
 * depth 1, dual basis): frames must then be exactly 223 bytes; after the 223rd
 * byte in_ready stays low while the 32 parity bytes are sent. Parity is
 * randomized along with the data, as the standard specifies. Field polynomial
 * 0x187, roots alpha^(11*(112+j)), j=0..31; checked against gr-satellites'
 * encode_rs (test/ccsds_rs_vectors.json).
 *
 * punc_cfg (sampled while rst is high) selects the punctured codes of 131.0-B
 * section 3.4 / table 3-1: 0 = rate 1/2 (G2 inverted), 1 = 2/3, 2 = 3/4,
 * 3 = 5/6, 4 = 7/8 (no inversion on punctured codes, 3.4.1(5)); other codes
 * mean 1/2. The puncture pattern runs continuously from reset (the receiver
 * resolves its phase, as it must, since the ASM is only visible after
 * decoding). When a bit time sends one channel symbol only, out_single is
 * high and the symbol is in out_sym[1]; otherwise out_sym = {C1, C2}.
 */
`default_nettype none

module ccsds_tx (
    input  wire       clk,
    input  wire       rst,
    input  wire       rand_en,
    input  wire       conv_bypass,
    input  wire       rs_en,
    input  wire [2:0] punc_cfg,

    input  wire       in_valid,
    input  wire       in_first,
    input  wire [7:0] in_byte,
    output wire       in_ready,

    output reg        out_valid,
    output reg  [1:0] out_sym,
    output reg        out_first,   // with the first symbol of each ASM
    output reg        out_single,  // only out_sym[1] is a channel symbol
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

  // ---- RS(255,223) encoder ----
  // Generator g(x) = prod (x - alpha^(11*(112+j))), coefficients g[0..31]
  // (g[32] = 1), conventional basis.
  localparam [8*32-1:0] RS_G = {
    8'h5b, 8'h7f, 8'h56, 8'h10, 8'h1e, 8'h0d, 8'heb, 8'h61,
    8'ha5, 8'h08, 8'h2a, 8'h36, 8'h56, 8'hab, 8'h20, 8'h71,
    8'h20, 8'hab, 8'h56, 8'h36, 8'h2a, 8'h08, 8'ha5, 8'h61,
    8'heb, 8'h0d, 8'h1e, 8'h10, 8'h56, 8'h7f, 8'h5b, 8'h01};  // g[31] ... g[0]

  // GF(2^8) multiply, field polynomial x^8+x^7+x^2+x+1. One operand is a
  // constant at every use, so each call is a small XOR network.
  function automatic [7:0] gmul(input [7:0] a, input [7:0] b);
    integer k;
    reg [7:0] acc, x;
    begin
      acc = 8'h00; x = a;
      for (k = 0; k < 8; k = k + 1) begin
        if (b[k]) acc = acc ^ x;
        x = x[7] ? ({x[6:0], 1'b0} ^ 8'h87) : {x[6:0], 1'b0};
      end
      gmul = acc;
    end
  endfunction

  // Berlekamp dual basis <-> conventional basis (linear maps; columns are the
  // images of the unit vectors, from libfec's ccsds_tal tables).
  function automatic [7:0] lin8(input [7:0] v, input [63:0] cols);
    integer k;
    begin
      lin8 = 8'h00;
      for (k = 0; k < 8; k = k + 1)
        if (v[k]) lin8 = lin8 ^ cols[8*k +: 8];
    end
  endfunction
  localparam [63:0] TO_DUAL   = {8'h8d, 8'hef, 8'hec, 8'h86, 8'hfa, 8'h99, 8'haf, 8'h7b};
  localparam [63:0] FROM_DUAL = {8'hc5, 8'h42, 8'h2e, 8'hfd, 8'hf0, 8'h79, 8'hac, 8'hcc};

  reg [7:0] par [0:31];   // parity register, par[31] goes out first
  reg [7:0] rs_cnt;       // data bytes of the current codeblock
  reg       par_phase;    // sending the 32 parity bytes
  reg [4:0] par_cnt;

  wire [7:0] rs_fb = lin8(in_byte, FROM_DUAL) ^ par[31];

  wire start_asm = in_valid && in_first && !asm_done && !asm_busy && !par_phase;
  assign in_ready = (cnt == 0) && !asm_busy && !par_phase && (asm_done || !in_first);

  wire       shift_en = (cnt != 0) && (!out_valid || out_ready);
  wire       bit_now  = sh[7];

  // ---- K=7 encoder ----
  reg [5:0] d;           // d[0] = u(n-1) ... d[5] = u(n-6)
  wire g1 = bit_now ^ d[0] ^ d[1] ^ d[2] ^ d[5];          // 1+D+D^2+D^3+D^6
  wire g2u = bit_now ^ d[1] ^ d[2] ^ d[4] ^ d[5];         // 1+D^2+D^3+D^5+D^6

  // ---- puncturing (table 3-1): {C1, C2} transmit mask per bit time ----
  reg [2:0] punc;        // rate code, 0 = 1/2
  reg [2:0] ph;          // position in the pattern
  reg [1:0] pmask;
  reg [2:0] plast;
  always @* begin
    pmask = 2'b11; plast = 3'd0;
    case (punc)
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
  wire g2 = (punc == 3'd0) ? ~g2u : g2u;   // G2 inverted at rate 1/2 only

  integer j;
  always @(posedge clk) begin
    if (rst || start_asm) begin
      for (j = 0; j < 32; j = j + 1) par[j] <= 8'h00;
      rs_cnt <= 8'd0; par_phase <= 1'b0; par_cnt <= 5'd0;
    end else if (cnt == 0 && !asm_busy) begin
      if (par_phase) begin
        for (j = 31; j > 0; j = j - 1) par[j] <= par[j-1];
        par[0] <= 8'h00;
        par_cnt <= par_cnt + 5'd1;
        if (par_cnt == 5'd31) par_phase <= 1'b0;
      end else if (rs_en && in_valid && in_ready) begin
        for (j = 31; j > 0; j = j - 1) par[j] <= par[j-1] ^ gmul(rs_fb, RS_G[8*j +: 8]);
        par[0] <= gmul(rs_fb, RS_G[7:0]);
        if (rs_cnt == 8'd222) begin
          rs_cnt <= 8'd0; par_phase <= 1'b1;
        end else
          rs_cnt <= rs_cnt + 8'd1;
      end
    end
  end

  always @(posedge clk) begin
    if (rst) begin
      sh <= 8'h00; cnt <= 4'd0;
      asm_idx <= 2'd0; asm_busy <= 1'b0; asm_done <= 1'b0; first_pend <= 1'b0;
      lfsr <= 8'hFF;
      d <= 6'd0;
      punc <= (punc_cfg <= 3'd4) ? punc_cfg : 3'd0;
      ph <= 3'd0;
      out_valid <= 1'b0; out_sym <= 2'b00; out_first <= 1'b0; out_single <= 1'b0;
    end else begin
      // output register
      if (shift_en) begin
        out_valid <= 1'b1;
        out_sym   <= conv_bypass       ? {bit_now, 1'b0} :
                     (pmask == 2'b11) ? {g1, g2} :
                     pmask[1]         ? {g1, 1'b0} : {g2, 1'b0};
        out_single <= !conv_bypass && (pmask != 2'b11);
        if (!conv_bypass) ph <= (ph == plast) ? 3'd0 : ph + 3'd1;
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
        end else if (par_phase) begin
          sh  <= lin8(par[31], TO_DUAL) ^ (rand_en ? lfsr : 8'h00);
          cnt <= 4'd8;
          lfsr <= lfsr8(lfsr);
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
