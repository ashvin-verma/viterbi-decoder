// Testbench for hsv_ber: programs the register block, runs for +cycles fast
// clocks (LIMIT register), takes a snapshot and prints the counters of every
// core. run_ber.sh compares them with the bit-exact model.
`timescale 1ns/1ps
module tb_hsv_ber;
    parameter NCORE = 2;
    parameter ARCH  = 2;
    reg clk = 0, aclk = 0, arst_n = 0;
    always #1 clk = ~clk;
    always #3.7 aclk = ~aclk;

    reg         wr_en = 0;
    reg  [9:0]  wr_addr = 0, rd_addr = 0;
    reg  [31:0] wr_data = 0;
    wire [31:0] rd_data;
    hsv_ber #(.NCORE(NCORE), .ARCH(ARCH)) dut (.clk(clk), .aclk(aclk), .arst_n(arst_n),
        .wr_en(wr_en), .wr_addr(wr_addr), .wr_data(wr_data), .rd_addr(rd_addr), .rd_data(rd_data));

    task wr(input [9:0] a, input [31:0] d);
        begin @(posedge aclk); wr_en <= 1; wr_addr <= a; wr_data <= d; @(posedge aclk); wr_en <= 0; end
    endtask
    reg [31:0] rv;
    task rd(input [9:0] a);
        begin @(posedge aclk); rd_addr <= a; @(posedge aclk); @(posedge aclk); rv = rd_data; end
    endtask
    reg [63:0] v64;
    task rd64(input [9:0] a);
        begin rd(a); v64[31:0] = rv; rd(a + 1); v64[63:32] = rv; end
    endtask

    integer rate, qmode, gain, scale, seed, cycles, i;
    reg [63:0] cyc, errs, bits, raw;
    initial begin
        if (!$value$plusargs("rate=%d", rate)) rate = 0;
        if (!$value$plusargs("qmode=%d", qmode)) qmode = 0;
        if (!$value$plusargs("gain=%d", gain)) gain = 32768;
        if (!$value$plusargs("scale=%d", scale)) scale = 0;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("cycles=%d", cycles)) cycles = 20000;
        repeat (5) @(posedge aclk);
        arst_n <= 1;
        rd(1); $display("STATUS %h", rv);
        wr(2, (qmode << 4) | rate); wr(3, gain); wr(4, scale); wr(5, seed);
        wr(6, cycles); wr(7, 0);
        wr(0, 1);                                   // start
        rd(1);
        while (!rv[0]) rd(1);                       // running
        while (rv[0]) begin repeat (50) @(posedge aclk); rd(1); end
        wr(0, 4);                                   // snapshot
        rd(1);
        while (!rv[1]) rd(1);
        rd64(8); cyc = v64;
        for (i = 0; i < NCORE; i = i + 1) begin
            rd64(64 + 8*i);     errs = v64;
            rd64(64 + 8*i + 2); bits = v64;
            rd64(64 + 8*i + 4); raw  = v64;
            $display("RTL core %0d: cyc %0d bits %0d errs %0d raw %0d", i, cyc, bits, errs, raw);
        end
        $finish;
    end
endmodule
