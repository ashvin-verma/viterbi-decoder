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
 * encode_rs (test/ccsds_rs_vectors.json). The encoder is bit-serial; its
 * parity register is a 256-bit shift chain that can live outside this module
 * (EXT_PAR, par_* ports).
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

module ccsds_tx #(
    // 1: the RS parity register is outside this module, behind the par_* ports
    // (on the K=7 chip: a path-metric bank of the decoder, which is held in
    // reset while the transmitter runs). 0: 256 flops in here.
    // 2: the parity is a byte memory behind rs_par_mem (par_upd, par_consume,
    // par_z, par_busy; par_top is P[31]); a byte then waits for the memory.
    parameter EXT_PAR = 0
) (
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
    input  wire       out_ready,

    // RS parity register: a 256-bit shift chain, 32 stages of 8 bits. On every
    // clock with par_shift high each stage moves one place, and stage j takes
    // in  (the bit leaving stage j-1, or 0 if par_fresh or j = 0) ^ par_tap[j].
    // par_top is the last stage, bit 7 the next to leave. par_shift, par_fresh
    // and par_tap are 0 from the first clock with rst high.
    output wire        par_shift,
    output wire        par_fresh,
    output wire [31:0] par_tap,
    input  wire [7:0]  par_top,

    // EXT_PAR = 2 only (leave the outputs open and tie par_busy to 0 otherwise)
    output wire        par_upd,
    output wire        par_consume,
    output wire [7:0]  par_z,
    input  wire        par_busy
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

  // ---- RS(255,223) encoder, bit-serial (Berlekamp) ----
  // Generator g(x) = prod (x - alpha^(11*(112+j))), j = 0..31, over GF(2^8)
  // with field polynomial x^8+x^7+x^2+x+1. With P[0..31] the parity symbols
  // in the dual basis (the form the standard transmits), each data byte u does
  //     z = u ^ P[31];   P[j] <= P[j-1] ^ g[j]*z   (P[-1] = 0),
  // and P[31], P[30], ... follow the data.
  //
  // In the dual basis the constant multiplies come out one bit at a time:
  // bit 7 of g[j]*z is a fixed XOR of bits of z (T_MASK[j]), and bit 7-k is
  // that same XOR taken on z after k steps of an 8-bit LFSR. So z is loaded
  // once per data byte and stepped on the eight following clocks, while the
  // parity register, one 256-bit shift chain, moves a bit per clock with
  // par_tap[j] added at the input of stage j. That is done before the next
  // byte can load (a byte takes eight symbol times plus the load). Sending a
  // parity byte is the same eight shifts with z = 0. g(x) is palindromic:
  // 16 different taps.
  //
  // The chain is not cleared by reset or at a new frame (its flops may be
  // borrowed, EXT_PAR). par_zero says it reads as zero; the next data byte
  // then shifts in with the carries between stages cut (par_fresh), which
  // leaves exactly g[j]*z in stage j.
  localparam [8*32-1:0] T_MASK = {
    8'h6a, 8'h30, 8'hac, 8'hb1, 8'he3, 8'hc6, 8'h68, 8'hd3,
    8'hbc, 8'hc9, 8'h08, 8'hff, 8'hac, 8'hee, 8'hd5, 8'h62,
    8'hd5, 8'hee, 8'hac, 8'hff, 8'h08, 8'hc9, 8'hbc, 8'hd3,
    8'h68, 8'hc6, 8'he3, 8'hb1, 8'hac, 8'h30, 8'h6a, 8'h80};  // stage 31 ... 0

  reg [7:0] z;           // feedback symbol, one LFSR step per chain shift
  reg [3:0] rs_bits;     // chain shifts left to do for the byte in flight
  reg       par_zero;    // chain reads as zero (after reset / at a new frame)
  reg       fresh;       // byte in flight is the first onto a zero chain
  reg [7:0] rs_cnt;      // data bytes of the current codeblock; parity bytes sent
  reg       par_phase;   // sending the 32 parity bytes

  wire [7:0] top;        // last stage of the chain = next parity byte

  assign par_shift = (rs_bits != 4'd0);
  assign par_fresh = (EXT_PAR == 2) ? par_zero : fresh;
  genvar gt;
  generate
    for (gt = 0; gt < 32; gt = gt + 1) begin : g_tap
      assign par_tap[gt] = ^(z & T_MASK[8*gt +: 8]);
    end
    if (EXT_PAR) begin : g_ext
      assign top = par_top;
    end else begin : g_int
      reg  [255:0] chain;
      wire [255:0] prev = {chain[254:0], 1'b0};
      integer c;
      always @(posedge clk) begin
        if (par_shift) begin
          for (c = 0; c < 256; c = c + 1)
            chain[c] <= (c % 8 == 0) ? ((prev[c] & ~fresh) ^ par_tap[c / 8]) : prev[c];
        end
      end
      assign top = chain[255:248];
      wire _unused_par_top = &{par_top, 1'b0};
    end
  endgenerate

  // The parity memory is busy for a while after each byte (EXT_PAR = 2).
  wire par_wait = (EXT_PAR == 2) && par_busy;

  wire start_asm = in_valid && in_first && !asm_done && !asm_busy && !par_phase;
  assign in_ready = (cnt == 0) && !asm_busy && !par_phase && (asm_done || !in_first) && !par_wait;

  assign par_upd     = (EXT_PAR == 2) && rs_en && in_valid && in_ready;
  assign par_consume = (EXT_PAR == 2) && (cnt == 0) && !asm_busy && par_phase && !par_wait;
  assign par_z       = in_byte ^ (par_zero ? 8'h00 : top);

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

  // Codeblock counters. rs_cnt counts the 223 data bytes, then the 32 parity
  // bytes (it is back at 0 when par_phase starts).
  always @(posedge clk) begin
    if (rst || start_asm) begin
      rs_cnt <= 8'd0; par_phase <= 1'b0; par_zero <= 1'b1;
    end else if (cnt == 0 && !asm_busy) begin
      if (par_phase) begin
        if (par_wait) begin
          // the parity byte is not there yet
        end else if (rs_cnt[4:0] == 5'd31) begin
          rs_cnt <= 8'd0; par_phase <= 1'b0;
        end else
          rs_cnt <= rs_cnt + 8'd1;
      end else if (rs_en && in_valid && in_ready) begin
        par_zero <= 1'b0;
        if (rs_cnt == 8'd222) begin
          rs_cnt <= 8'd0; par_phase <= 1'b1;
        end else
          rs_cnt <= rs_cnt + 8'd1;
      end
    end
  end

  // Feedback symbol and chain shifts. A load (cnt == 0) always finds
  // rs_bits == 0: the byte before it took eight symbol times.
  always @(posedge clk) begin
    if (rst) begin
      z <= 8'h00; rs_bits <= 4'd0; fresh <= 1'b0;
    end else begin
      if (rs_bits != 4'd0) begin
        rs_bits <= rs_bits - 4'd1;
        z <= {z[6:0], z[7] ^ z[6] ^ z[4] ^ z[0]};
      end
      if (cnt == 0 && !asm_busy) begin
        if (par_phase) begin                         // parity byte: shift it out
          z <= 8'h00; fresh <= 1'b0; rs_bits <= 4'd8;
        end else if (rs_en && in_valid && in_ready) begin   // data byte: fold it in
          z <= in_byte ^ (par_zero ? 8'h00 : top);
          fresh <= par_zero; rs_bits <= 4'd8;
        end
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
          if (!par_wait) begin
            sh  <= top ^ (rand_en ? lfsr : 8'h00);
            cnt <= 4'd8;
            lfsr <= lfsr8(lfsr);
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
