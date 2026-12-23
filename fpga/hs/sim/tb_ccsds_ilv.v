// ccsds_ilv: deinterleave against chain_ref.py (ilv), then interleave again
// and compare with the input.
`timescale 1ns/1ps
module tb_ccsds_ilv;
    parameter DEPTH = 5;
    parameter NMAX  = 20000;
    reg clk = 0, rst = 1;
    always #1 clk = ~clk;
    reg [11:0] stim [0:NMAX-1];
    reg [15:0] expd [0:NMAX-1];
    reg [1023:0] pre;
    integer n, i, k = 0, g1 = 0, g2 = 0, bad1 = 0, bad2 = 0, seed = 3, gapmode;
    reg in_valid = 0, in_first = 0;
    reg [7:0] in_byte = 0;
    wire dv, df, dl, rv, rf, rl;
    wire [2:0] dc, rc;
    wire [7:0] dbt, rbt;
    ccsds_ilv #(.DEINT(1)) u_de (.clk(clk), .rst(rst), .depth(DEPTH[3:0]), .go(1'b1), .pend(), .busy(), .in_valid(in_valid), .in_first(in_first),
        .in_byte(in_byte), .out_valid(dv), .out_first(df), .out_last(dl), .out_cw(dc), .out_byte(dbt));
    // back: codeword order in, channel order out
    reg bf = 1;
    always @(posedge clk) if (dv) bf <= dl;
    ccsds_ilv #(.DEINT(0)) u_re (.clk(clk), .rst(rst), .depth(DEPTH[3:0]), .go(1'b1), .pend(), .busy(), .in_valid(dv), .in_first(df & bf),
        .in_byte(dbt), .out_valid(rv), .out_first(rf), .out_last(rl), .out_cw(rc), .out_byte(rbt));
    always @(posedge clk) begin
        if (dv) begin
            if ({1'b0, dc, 2'b00, dl, df, dbt} !== expd[g1]) begin
                bad1 = bad1 + 1; if (bad1 < 5) $display("deint %0d: got %h exp %h", g1, {1'b0, dc, 2'b00, dl, df, dbt}, expd[g1]);
            end
            g1 = g1 + 1;
        end
        if (rv) begin
            if ({rf, rbt} !== stim[g2][8:0]) begin
                bad2 = bad2 + 1; if (bad2 < 5) $display("reint %0d: got %h exp %h", g2, {rf, rbt}, stim[g2][8:0]);
            end
            g2 = g2 + 1;
        end
    end
    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "ilv";
        if (!$value$plusargs("gap=%d", gapmode)) gapmode = 7;
        for (i = 0; i < NMAX; i = i + 1) stim[i] = 12'hxxx;
        $readmemh({pre, "_in.hex"}, stim);
        $readmemh({pre, "_exp.hex"}, expd);
        n = 0; while (n < NMAX && stim[n] !== 12'hxxx) n = n + 1;
        repeat (5) @(posedge clk); rst <= 0;
        while (k < n) begin
            @(posedge clk);
            if (($random(seed) & gapmode) == 0) begin
                in_valid <= 1; in_first <= stim[k][8]; in_byte <= stim[k][7:0]; k = k + 1;
            end else in_valid <= 0;
        end
        @(posedge clk); in_valid <= 0;
        repeat (255 * 2 * DEPTH + 100) @(posedge clk);
        $display("RESULT ilv depth %0d: %0d bytes in, deint %0d out %0d wrong, reint %0d out %0d wrong -> %s",
                 DEPTH, n, g1, bad1, g2, bad2, (bad1 == 0 && bad2 == 0 && g1 == n && g2 == n) ? "PASS" : "FAIL");
        $finish;
    end
endmodule
