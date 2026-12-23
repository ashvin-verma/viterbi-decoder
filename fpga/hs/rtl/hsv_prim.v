// =============================================================================
// hsv_prim.v -- small building blocks of the high-speed Viterbi decoder
// =============================================================================
`default_nettype none

// -----------------------------------------------------------------------------
// hsv_creg: register of a design that carries C interleaved streams ("C-slow").
//
// Clock n belongs to stream n mod C. q is the value of the stream that owns
// the current clock. With en high that stream takes d; with en low it keeps its
// value (which travels once round the C-deep delay line). C = 1 is a plain
// register with clock enable. rst must be held for at least C clocks.
// -----------------------------------------------------------------------------
module hsv_creg #(
    parameter C    = 2,
    parameter W    = 1,
    parameter [W-1:0] INIT = {W{1'b0}},
    parameter RST  = 1            // 0: no reset (data path)
) (
    input  wire         clk,
    input  wire         rst,
    input  wire         en,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    integer i;
    generate
        if (C == 1) begin : g_c1
            reg [W-1:0] r = INIT;
            always @(posedge clk) begin
                if (RST != 0 && rst) r <= INIT;
                else if (en)         r <= d;
            end
            assign q = r;
        end else begin : g_cn
            reg [W-1:0] r [0:C-1];
            initial for (i = 0; i < C; i = i + 1) r[i] = INIT;
            always @(posedge clk) begin
                if (RST != 0 && rst) r[0] <= INIT;
                else                 r[0] <= en ? d : r[C-1];
                for (i = 1; i < C; i = i + 1) r[i] <= r[i-1];
            end
            assign q = r[C-1];
        end
    endgenerate
endmodule

// -----------------------------------------------------------------------------
// hsv_sdpram: simple dual-port RAM, synchronous read, one write port.
// Read data is two clocks behind the address with OREG = 1 (block RAM output
// register), one clock with OREG = 0.
// -----------------------------------------------------------------------------
module hsv_sdpram #(
    parameter AW    = 10,
    parameter DW    = 64,
    parameter OREG  = 1,
    parameter STYLE = "block",
    // "no": the user never reads the address it writes in the same clock. A
    // block RAM can then run in its fast (write-first) mode, 388 MHz instead
    // of 340 MHz at -1. "auto": such a read returns the old data.
    parameter RWCOLL = "auto"
) (
    input  wire          clk,
    input  wire          we,
    input  wire [AW-1:0] wa,
    input  wire [DW-1:0] wd,
    input  wire [AW-1:0] ra,
    output wire [DW-1:0] rd
);
    (* ram_style = STYLE, rw_addr_collision = RWCOLL *) reg [DW-1:0] mem [0:(1<<AW)-1];
    reg [DW-1:0] q0 = {DW{1'b0}}, q1 = {DW{1'b0}};
    integer i;
    initial for (i = 0; i < (1 << AW); i = i + 1) mem[i] = {DW{1'b0}};
    always @(posedge clk) begin
        if (we) mem[wa] <= wd;
        q0 <= mem[ra];
        q1 <= q0;
    end
    assign rd = (OREG != 0) ? q1 : q0;
endmodule

`default_nettype wire
