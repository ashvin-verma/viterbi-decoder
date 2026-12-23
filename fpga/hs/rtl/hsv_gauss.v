// =============================================================================
// hsv_gauss.v -- Gaussian noise source for the on-chip test channel
//
// Box-Muller, two independent N(0,1) samples every clock:
//     n0 = r cos(t),  n1 = r sin(t),  r = sqrt(-2 ln u),  t uniform on the circle
// with both functions from block-RAM tables and the two products in DSP48s.
//
//   u:  e = number of leading zeros of a 64-bit uniform word (so P(e) = 2^-(e+1),
//       e = 63 also standing for "all zero"), m = 7 more uniform bits;
//       u = 2^-(e+1) (1 + (m + 0.5)/128). The bits after the leading one of the
//       word would do for m, but any independent bits have the same
//       distribution and need no barrel shifter.
//       Radius table: 64 x 128 entries, unsigned with 13 fraction bits; the
//       largest radius is 9.4, so the tails are right down to about 1e-19.
//   t:  11 bits, 2048 points at (i + 0.5)/2048 of a turn; one table of cosines,
//       read a quarter turn back for the sine.
//
// fpga/hs/model/gen_tables.py writes the tables and, with "check", enumerates
// every output with its probability: |F - Phi| < 3e-4 everywhere (largest in
// the middle of the distribution) and the tail probabilities beyond 1..8
// sigma within 2e-4 of Q(x), relative.
//
// Uniform bits: three linear generators of L'Ecuyer (lfsr113, taus88,
// lfsr113), 96 bits per clock, each new bit an XOR of three state bits.
//
// Outputs: signed, 20 fraction bits (|n| < 9.5), new pair every clock from
// 13 clocks after init falls. The radius table is outside (hsv_ftab) so that
// two generators can share one block RAM through its two ports.
// =============================================================================
`default_nettype none

// L'Ecuyer 1996, period about 2^88
module hsv_taus88 #(
    parameter [31:0] SALT = 32'd0
) (
    input  wire        clk,
    input  wire [1:0]  init,       // two copies of the same signal
    input  wire [31:0] seed,
    output reg  [31:0] o = 32'd0
);
    reg [31:0] s1 = 32'h8000_0001, s2 = 32'h8000_0002, s3 = 32'h8000_0003;
    wire [31:0] n1 = ((s1 & 32'hFFFFFFFE) << 12) ^ (((s1 << 13) ^ s1) >> 19);
    wire [31:0] n2 = ((s2 & 32'hFFFFFFF8) << 4)  ^ (((s2 << 2)  ^ s2) >> 25);
    wire [31:0] n3 = ((s3 & 32'hFFFFFFF0) << 17) ^ (((s3 << 3)  ^ s3) >> 11);
    always @(posedge clk) begin
        s1 <= init[0] ? (seed ^ SALT ^ 32'h243F6A88) | 32'h8000_0000 : n1;
        s2 <= init[1] ? (seed ^ SALT ^ 32'h85A308D3) | 32'h8000_0000 : n2;
        s3 <= init[1] ? (seed ^ SALT ^ 32'h13198A2E) | 32'h8000_0000 : n3;
        o <= s1 ^ s2 ^ s3;
    end
endmodule

// L'Ecuyer 1999, period about 2^113
module hsv_lfsr113 #(
    parameter [31:0] SALT = 32'd0
) (
    input  wire        clk,
    input  wire [1:0]  init,       // two copies of the same signal
    input  wire [31:0] seed,
    output reg  [31:0] o = 32'd0
);
    reg [31:0] z1 = 32'h8000_0001, z2 = 32'h8000_0002, z3 = 32'h8000_0003, z4 = 32'h8000_0004;
    wire [31:0] n1 = ((z1 & 32'hFFFFFFFE) << 18) ^ (((z1 << 6)  ^ z1) >> 13);
    wire [31:0] n2 = ((z2 & 32'hFFFFFFF8) << 2)  ^ (((z2 << 2)  ^ z2) >> 27);
    wire [31:0] n3 = ((z3 & 32'hFFFFFFF0) << 7)  ^ (((z3 << 13) ^ z3) >> 21);
    wire [31:0] n4 = ((z4 & 32'hFFFFFF80) << 13) ^ (((z4 << 3)  ^ z4) >> 12);
    always @(posedge clk) begin
        z1 <= init[0] ? (seed ^ SALT ^ 32'h03707344) | 32'h8000_0000 : n1;
        z2 <= init[0] ? (seed ^ SALT ^ 32'hA4093822) | 32'h8000_0000 : n2;
        z3 <= init[1] ? (seed ^ SALT ^ 32'h299F31D0) | 32'h8000_0000 : n3;
        z4 <= init[1] ? (seed ^ SALT ^ 32'h082EFA98) | 32'h8000_0000 : n4;
        o <= z1 ^ z2 ^ z3 ^ z4;
    end
endmodule

// Radius table, two read ports (one block RAM for two generators). Data two
// clocks after the address.
module hsv_ftab (
    input  wire        clk,
    input  wire [12:0] aa,
    output reg  [16:0] qa = 17'd0,
    input  wire [12:0] ab,
    output reg  [16:0] qb = 17'd0
);
    (* rom_style = "block" *) reg [16:0] mem [0:8191];
    initial $readmemh("hsv_ftab.mem", mem);
    reg [16:0] ra = 17'd0, rb = 17'd0;
    always @(posedge clk) begin ra <= mem[aa]; qa <= ra; end
    always @(posedge clk) begin rb <= mem[ab]; qb <= rb; end
endmodule

module hsv_gauss #(
    parameter [31:0] SALT = 32'd0
) (
    input  wire               clk,
    input  wire [5:0]         init,       // synchronous, loads the seeds; six copies of one register,
                                          // each has some 60 state bits to set
    input  wire [31:0]        seed,
    output wire [12:0]        f_addr,
    input  wire [16:0]        f_data,     // hsv_ftab, two clocks after f_addr
    output wire signed [24:0] n0,
    output wire signed [24:0] n1
);
    // ---------------------------------------------------------------- uniform bits
    wire [31:0] wa, wb, wc;
    hsv_lfsr113 #(.SALT(SALT ^ 32'h1F83D9AB)) u_a (.clk(clk), .init(init[1:0]), .seed(seed), .o(wa));
    hsv_taus88  #(.SALT(SALT ^ 32'h5BE0CD19)) u_b (.clk(clk), .init(init[3:2]), .seed(seed), .o(wb));
    hsv_lfsr113 #(.SALT(SALT ^ 32'hCBBB9D5D)) u_c (.clk(clk), .init(init[5:4]), .seed(seed), .o(wc));

    // ---------------------------------------------------------------- leading zeros of {wa, wb}
    function [3:0] lzb;            // {nonzero, leading zeros} of a byte
        input [7:0] b;
        begin
            casez (b)
                8'b1???????: lzb = 4'b1000;
                8'b01??????: lzb = 4'b1001;
                8'b001?????: lzb = 4'b1010;
                8'b0001????: lzb = 4'b1011;
                8'b00001???: lzb = 4'b1100;
                8'b000001??: lzb = 4'b1101;
                8'b0000001?: lzb = 4'b1110;
                8'b00000001: lzb = 4'b1111;
                default:     lzb = 4'b0000;
            endcase
        end
    endfunction

    wire [63:0] w64 = {wa, wb};
    reg  [31:0] b1 = 32'd0;        // {nz, lz} per byte, byte 0 = most significant
    reg  [23:0] l2 = 24'd0;
    reg  [2:0]  hi2 = 3'd0;
    reg         z2 = 1'b0;
    reg  [5:0]  e3 = 6'd0;
    reg  [17:0] x1 = 18'd0, x2 = 18'd0, x3 = 18'd0;   // {angle[10:0], m[6:0]} alongside
    // table addresses: a register behind the logic and one at the block RAM
    reg  [12:0] fa0 = 13'd0;
    reg  [10:0] ac0 = 11'd0, as0 = 11'd0;
    (* dont_touch = "true" *) reg [12:0] fa1 = 13'd0;
    (* dont_touch = "true" *) reg [10:0] ang_c = 11'd0, ang_s = 11'd0;
    assign f_addr = fa1;
    integer i;
    reg [2:0] first;
    reg       any;
    always @(posedge clk) begin
        for (i = 0; i < 8; i = i + 1) b1[4*i +: 4] <= lzb(w64[63 - 8*i -: 8]);
        x1 <= wc[17:0];
        // first non-zero byte
        first = 3'd0; any = 1'b0;
        for (i = 7; i >= 0; i = i - 1) if (b1[4*i + 3]) begin first = i[2:0]; any = 1'b1; end
        hi2 <= first; z2 <= ~any;
        for (i = 0; i < 8; i = i + 1) l2[3*i +: 3] <= b1[4*i +: 3];
        x2 <= x1;
        e3 <= z2 ? 6'd63 : {hi2, l2[3*hi2 +: 3]};
        x3 <= x2;
        fa0 <= {e3, x3[6:0]};
        ac0 <= x3[17:7];
        as0 <= x3[17:7] - 11'd512;
        fa1 <= fa0; ang_c <= ac0; ang_s <= as0;
    end

    // ---------------------------------------------------------------- cosine table
    (* rom_style = "block" *) reg [17:0] trig [0:2047];
    initial $readmemh("hsv_trig.mem", trig);
    reg [17:0] tc0 = 18'd0, tc1 = 18'd0, ts0 = 18'd0, ts1 = 18'd0;
    always @(posedge clk) begin tc0 <= trig[ang_c]; tc1 <= tc0; end
    always @(posedge clk) begin ts0 <= trig[ang_s]; ts1 <= ts0; end

    // ---------------------------------------------------------------- r * cos, r * sin
    // r: 13 fraction bits, table: 16 -> product 29, rounded to 20
    (* use_dsp = "yes" *) reg signed [17:0] ca = 18'sd0, sa = 18'sd0, rb0 = 18'sd0, rb1 = 18'sd0;
    (* use_dsp = "yes" *) reg signed [35:0] mc = 36'sd0, ms = 36'sd0, pc = 36'sd0, ps = 36'sd0;
    // one fabric register between each ROM and the multipliers: block RAM and
    // DSP columns are not next to each other
    (* dont_touch = "true" *) reg [17:0] tc2 = 18'd0, ts2 = 18'd0;
    (* dont_touch = "true" *) reg [16:0] fd0 = 17'd0, fd1 = 17'd0;
    always @(posedge clk) begin
        tc2 <= tc1; ts2 <= ts1; fd0 <= f_data; fd1 <= f_data;
        ca  <= $signed(tc2);
        sa  <= $signed(ts2);
        rb0 <= $signed({1'b0, fd0});
        rb1 <= $signed({1'b0, fd1});
        mc  <= ca * rb0;
        ms  <= sa * rb1;
        pc  <= mc + 36'sd256;
        ps  <= ms + 36'sd256;
    end
    assign n0 = pc[33:9];
    assign n1 = ps[33:9];
endmodule

`default_nettype wire
