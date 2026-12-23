// Testbench for rs_dec against vectors from fpga/hs/model/rs_ref.py (gen).
// Plays the per-clock stimulus, and checks every output byte, out_first /
// out_last / out_fail / out_nerr, that each codeword comes out as one unbroken
// burst, the fixed latency, and that no codeword is lost or invented.
`timescale 1ns/1ps
module tb_rs_dec;
    parameter DUAL   = 1;
    parameter LAT    = 496;          // last byte in -> first byte out
    parameter MAXCLK = 1 << 20;
    parameter MAXEXP = 1 << 19;

    reg clk = 0;
    always #1 clk = ~clk;

    reg [10:0] stim [0:MAXCLK-1];
    reg [7:0]  expd [0:MAXEXP-1];
    reg [1023:0] pre;
    integer nclk, ncw;

    reg        rst = 1, in_valid = 0, in_first = 0;
    reg [7:0]  in_byte = 0;
    wire       out_valid, out_first, out_last, out_fail;
    wire [7:0] out_byte;
    wire [4:0] out_nerr;
    rs_dec dut (.clk(clk), .rst(rst), .dual(DUAL[0]), .in_valid(in_valid), .in_first(in_first),
        .in_byte(in_byte), .out_valid(out_valid), .out_first(out_first), .out_last(out_last),
        .out_byte(out_byte), .out_fail(out_fail), .out_nerr(out_nerr));

    integer cyc = 0, n = 0, pos = 0, cw = 0;
    integer bad_byte = 0, bad_flag = 0, bad_frame = 0, bad_lat = 0, nfail = 0, ncorr = 0;
    integer lastq [0:15], qw = 0, qr = 0;
    reg [10:0] s;
    reg [7:0]  st;

    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "rs";
        if (!$value$plusargs("nclk=%d", nclk)) nclk = 0;
        if (!$value$plusargs("ncw=%d", ncw)) ncw = 0;
        $readmemh({pre, "_stim.hex"}, stim);
        $readmemh({pre, "_exp.hex"}, expd);
        repeat (20) @(posedge clk);
        rst <= 0;
    end

    always @(posedge clk) begin
        cyc <= cyc + 1;
        // ---- drive
        if (!rst && n < nclk) begin
            s = stim[n];
            in_valid <= s[9]; in_first <= s[8]; in_byte <= s[7:0];
            if (s[10]) begin lastq[qw % 16] = cyc; qw = qw + 1; end
            n = n + 1;
        end else begin
            in_valid <= 0;
        end
        // ---- check
        if (!rst) begin
            if (out_valid === 1'b1) begin
                if (pos == 0) begin
                    if (qr == qw || cyc - 1 - lastq[qr % 16] != LAT) begin
                        bad_lat = bad_lat + 1;
                        if (bad_lat < 5) $display("latency: codeword %0d first byte %0d clocks after its last byte",
                                                  cw, cyc - 1 - lastq[qr % 16]);
                    end
                    qr = qr + 1;
                end
                st = expd[256 * cw + 255];
                if (out_byte !== expd[256 * cw + pos]) begin
                    bad_byte = bad_byte + 1;
                    if (bad_byte < 10) $display("BYTE codeword %0d pos %0d: got %h want %h", cw, pos, out_byte, expd[256 * cw + pos]);
                end
                if (out_first !== (pos == 0) || out_last !== (pos == 254)) bad_frame = bad_frame + 1;
                if (out_fail !== st[5] || out_nerr !== st[4:0]) begin
                    bad_flag = bad_flag + 1;
                    if (bad_flag < 10) $display("FLAG codeword %0d pos %0d: fail %b nerr %0d, want %b %0d",
                                                cw, pos, out_fail, out_nerr, st[5], st[4:0]);
                end
                if (pos == 254) begin
                    pos = 0; cw = cw + 1;
                    if (out_fail) nfail = nfail + 1; else if (out_nerr != 0) ncorr = ncorr + 1;
                end else pos = pos + 1;
            end else begin
                if (pos != 0) begin
                    bad_frame = bad_frame + 1;
                    if (bad_frame < 5) $display("burst of codeword %0d broken at pos %0d", cw, pos);
                end
                if (out_valid !== 1'b0 || out_first !== 1'b0 || out_last !== 1'b0) bad_frame = bad_frame + 1;
            end
        end
        if (n >= nclk && nclk > 0 && cyc > nclk + 100) begin
            $display("RESULT dual=%0d: %0d of %0d codewords out (%0d corrected, %0d flagged), byte errors %0d, flag errors %0d, framing errors %0d, latency errors %0d -> %s",
                     DUAL, cw, ncw, ncorr, nfail, bad_byte, bad_flag, bad_frame, bad_lat,
                     (cw == ncw && bad_byte == 0 && bad_flag == 0 && bad_frame == 0 && bad_lat == 0) ? "PASS" : "FAIL");
            $finish;
        end
    end
endmodule
