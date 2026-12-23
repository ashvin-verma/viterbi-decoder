// ccsds_fsync -> ccsds_derand -> hsv_afifo against chain_ref.py (fsync).
// Bits are driven with random gaps on the fast clock; the bytes are checked
// on the slow clock behind the FIFO.
`timescale 1ns/1ps
module tb_ccsds_frame;
    parameter NBITS = 30000;
    parameter FB    = 64;
    parameter GAP   = 1;
    reg clk = 0, rclk = 0, rst = 1;
    always #1 clk = ~clk;
    always #2.3 rclk = ~rclk;

    reg        bits [0:NBITS-1];
    reg [11:0] expd [0:NBITS/8];
    reg [1023:0] pre;
    integer nb, ne, i, seed = 5, k = 0, got = 0, bad = 0, ovfs = 0;
    reg in_valid = 0, in_bit = 0;
    wire fv, ff, fl, lock, inv, hit, miss;
    wire [7:0] fb;
    ccsds_fsync #(.LW(11)) u_fs (.clk(clk), .rst(rst), .frame_bytes(FB[10:0]), .tol(2'd2),
        .in_valid(in_valid), .in_bit(in_bit), .out_valid(fv), .out_first(ff), .out_last(fl),
        .out_byte(fb), .lock(lock), .inv(inv), .hit(hit), .miss(miss));
    wire dv, df, dl;
    wire [7:0] db;
    ccsds_derand u_dr (.clk(clk), .en(1'b1), .in_valid(fv), .in_first(ff), .in_last(fl), .in_byte(fb),
        .out_valid(dv), .out_first(df), .out_last(dl), .out_byte(db));
    wire ovf, rv;
    wire [9:0] rdat;
    hsv_afifo #(.DW(10), .AW(4)) u_ff (.wclk(clk), .wrst(rst), .wr_en(dv), .wr_data({df, dl, db}), .ovf(ovf),
        .rclk(rclk), .rrst(rst), .rd_valid(rv), .rd_data(rdat));

    integer hits = 0, misses = 0, locks = 0;
    reg lock_q = 0;
    always @(posedge clk) begin
        if (ovf) ovfs = ovfs + 1;
        if (hit) hits = hits + 1;
        if (miss) misses = misses + 1;
        lock_q <= lock;
        if (lock && !lock_q) locks = locks + 1;
    end
    always @(posedge rclk) if (rv) begin
        if (got >= ne || rdat !== expd[got][9:0]) begin
            bad = bad + 1;
            if (bad < 8) $display("byte %0d: got %h expected %h", got, rdat, expd[got][9:0]);
        end
        got = got + 1;
    end

    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "fs";
        for (i = 0; i <= NBITS/8; i = i + 1) expd[i] = 12'hxxx;
        $readmemh({pre, "_bits.hex"}, bits);
        $readmemh({pre, "_exp.hex"}, expd);
        nb = 0; while (nb < NBITS && bits[nb] !== 1'bx) nb = nb + 1;
        ne = 0; while (ne <= NBITS/8 && expd[ne] !== 12'hxxx) ne = ne + 1;
        repeat (10) @(posedge clk);
        rst <= 0;
        while (k < nb) begin
            @(posedge clk);
            if (GAP == 0 || ($random(seed) & 3) == 0) begin in_valid <= 1; in_bit <= bits[k]; k = k + 1; end
            else in_valid <= 0;
        end
        @(posedge clk); in_valid <= 0;
        repeat (200) @(posedge clk);
        $display("RESULT fsync/derand/afifo GAP=%0d: %0d bits in, %0d bytes out of %0d expected, %0d wrong, %0d overflows, %0d hits %0d misses %0d locks -> %s",
                 GAP, nb, got, ne, bad, ovfs, hits, misses, locks, (bad == 0 && got == ne && ovfs == 0) ? "PASS" : "FAIL");
        $finish;
    end
endmodule
