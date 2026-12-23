// hsv_afifo under pressure: bursts of back-to-back writes against a slower
// reader. Every word must come out once and in order, except the words the
// FIFO refused (ovf, one clock after the write).
`timescale 1ns/1ps
module tb_hsv_afifo;
    reg wclk = 0, rclk = 0, rst = 1;
    always #1 wclk = ~wclk;
    always #2.7 rclk = ~rclk;
    reg        wr_en = 0;
    reg [9:0]  wr_data = 0;
    wire       ovf, rd_valid;
    wire [9:0] rd_data;
    hsv_afifo #(.DW(10), .AW(4)) dut (.wclk(wclk), .wrst(rst), .wr_en(wr_en), .wr_data(wr_data), .ovf(ovf),
        .rclk(rclk), .rrst(rst), .rd_valid(rd_valid), .rd_data(rd_data));
    reg [9:0] q [0:65535];
    integer wp = 0, rp = 0, seed = 1, burst = 0, gap = 0, n = 0, drops = 0, bad = 0, got = 0, maxfill = 0;
    reg [9:0] nxt = 0;
    always @(posedge wclk) begin
        if (ovf) begin wp = wp - 1; drops = drops + 1; end        // the word written in the clock before
        if (wr_en) begin q[wp] = wr_data; wp = wp + 1; end
        if (wp - rp > maxfill) maxfill = wp - rp;
        if (rst) wr_en <= 0;
        else if (burst > 0) begin wr_en <= 1; wr_data <= nxt; nxt <= nxt + 1; burst = burst - 1; n = n + 1; end
        else begin
            wr_en <= 0;
            if (gap > 0) gap = gap - 1;
            else begin burst = 1 + ($random(seed) & 31); gap = $random(seed) & 127; end
        end
    end
    always @(posedge rclk) if (rd_valid) begin
        if (rp >= wp || q[rp] !== rd_data) begin bad = bad + 1; if (bad < 5) $display("word %0d: got %h expected %h", got, rd_data, q[rp]); end
        rp = rp + 1; got = got + 1;
    end
    initial begin
        repeat (10) @(posedge wclk); rst <= 0;
        repeat (200000) @(posedge wclk);
        burst = 0; gap = 1 << 30;
        repeat (200) @(posedge wclk);
        $display("RESULT afifo: %0d written, %0d refused (ovf), %0d read, %0d wrong, %0d left -> %s",
                 n, drops, got, bad, wp - rp, (bad == 0 && wp == rp && drops > 0 && got > 1000) ? "PASS" : "FAIL");
        $finish;
    end
endmodule
