`default_nettype none

// In-place path-metric memory: S = 2^M words, two banks of S/2, one butterfly
// (two words read, two words written) per clock.
//
// State s after symbol t lives at physical address a = s rotated right by t.
// The two predecessors {0,i} and {1,i} of a butterfly then differ in one
// address bit, `flip`, and its two results {i,0} and {i,1} belong at the same
// two addresses. So each result overwrites one of the metrics it was made
// from, and one copy of the metrics is enough. A word's bank is the parity of
// its address: whatever bit `flip` names, the pair has a word in each bank.
//   bank 0, word n   is address {^n, n}
//   bank 1, word w   is address {~^w, w};  its partner in bank 0 is w ^ flip.
//
// Timing (see vit_tech.v for the rule on writes). Butterfly n is read in the
// cycle cnt = n and its results are written in the next one. Each bank is two
// halves by word bit 0, used in turns, and each half has an address of its own
// that stays for two cycles: read in the first, written in the high phase of
// the second. One decoder per half so serves both ports.
//
// Each word carries one more bit, the survivor decision of its state. Nothing
// reads it through the memory: all S of them are the survivor row, in address
// order, complete from half a cycle after the last write. DEC = 0 leaves the
// bit out (dec_row is 0), for a survivor unit that collects the decisions
// itself (surv_unit, PACK).
module pm_mem #(
    parameter int M = 6,
    parameter int W = 5,
    parameter bit DEC = 1'b1
) (
    input  wire              clk,
    input  wire [M-2:0]      cnt,    // butterfly read in this cycle
    input  wire              run,    // cnt is real: write its results next cycle
    input  wire [M-1:0]      flip,   // one-hot; stable from the first read to the last write
    output wire [W-1:0]      rd0,    // bank 0
    output wire [W-1:0]      rd1,    // bank 1
    input  wire [W-1:0]      wr0,    // results of the butterfly before, from flops
    input  wire [W-1:0]      wr1,
    input  wire              dec0,
    input  wire              dec1,
    output wire [M-2:0]      wr_cnt, // butterfly being written in this cycle
    output wire [(1<<M)-1:0] dec_row // decision of the state at each address
);
  localparam int AW = M - 1;        // word address in a bank
  localparam int HW = AW - 1;       // word address in a half
  localparam int H  = 1 << HW;

  wire [HW-1:0] a_ev = cnt[AW-1:1]; // even butterflies: stays for cnt = 2k, 2k+1
  reg  [HW-1:0] a_od;               // odd ones: for cnt = 2k+1, 2k+2
  always_ff @(posedge clk) a_od <= a_ev;

  assign wr_cnt = cnt[0] ? {a_ev, 1'b0} : {a_od, 1'b1};

  wire pulse_ev, pulse_od;
  vit_pulse u_pe (.clk(clk), .en(run & ~cnt[0]), .pulse(pulse_ev));
  vit_pulse u_po (.clk(clk), .en(run &  cnt[0]), .pulse(pulse_od));

  // Address, pulse and read phase of each half. In bank 1 `flip` moves the
  // word: inside the half, or (flip[0]) to the other half.
  wire [HW-1:0] a   [0:3];
  wire          pul [0:3];
  assign a[0]   = a_ev;
  assign a[1]   = a_od;
  assign a[2]   = flip[0] ? a_od : (a_ev ^ flip[AW-1:1]);
  assign a[3]   = flip[0] ? a_ev : (a_od ^ flip[AW-1:1]);
  assign pul[0] = pulse_ev;
  assign pul[1] = pulse_od;
  assign pul[2] = flip[0] ? pulse_od : pulse_ev;
  assign pul[3] = flip[0] ? pulse_ev : pulse_od;

  wire [W-1:0] hrd [0:3];
  genvar h, w;
  generate
    for (h = 0; h < 4; h = h + 1) begin : g_half
      wire [H-1:0]   sel_i = H'(1) << a[h];
      wire [H-1:0]   sel;           // a word's select has W + 1 loads: a driver of its own behind the decoder's gate
      wire [H*W-1:0] gated;
      for (w = 0; w < H; w = w + 1) begin : g_word
        localparam int            BANK = h / 2;
        localparam logic [AW-1:0] WORD = AW'(2*w + (h % 2));
        localparam int            ADDR = int'({(^WORD) ^ (BANK == 1), WORD});
        wire [W:0] q;
        vit_buf #(.DRIVE(1)) u_sb (.a(sel_i[w]), .z(sel[w]));
        if (DEC) begin : g_dec
          vit_word #(.W(W + 1), .STRONG({1'b1, {W{1'b0}}})) u_w (   // the decision bit loads every survivor row
            .clk(clk), .pulse(pul[h]), .sel(sel[w]),
            .d((BANK == 1) ? {dec1, wr1} : {dec0, wr0}), .q(q)
          );
        end else begin : g_nodec
          vit_word #(.W(W)) u_w (
            .clk(clk), .pulse(pul[h]), .sel(sel[w]),
            .d((BANK == 1) ? wr1 : wr0), .q(q[W-1:0])
          );
          assign q[W] = 1'b0;
        end
        assign dec_row[ADDR]    = q[W];
        assign gated[w*W +: W]  = q[W-1:0] & {W{sel[w]}};
      end
      reg [W-1:0] o;
      integer i;
      always @* begin
        o = '0;
        for (i = 0; i < H; i = i + 1) o = o | gated[i*W +: W];
      end
      assign hrd[h] = o;
    end
  endgenerate

  assign rd0 = cnt[0]             ? hrd[1] : hrd[0];
  assign rd1 = (cnt[0] ^ flip[0]) ? hrd[3] : hrd[2];
endmodule

`default_nettype wire
