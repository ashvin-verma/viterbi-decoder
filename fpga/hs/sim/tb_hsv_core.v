// Testbench for hsv_core against vectors from fpga/hs/model/hsv_model (gen).
// Drives C interleaved streams with random gaps, checks every decoded bit and
// that out_valid follows in_valid by exactly LAT clocks once a stream is warm.
`timescale 1ns/1ps
module tb_hsv_core;
    parameter ARCH  = 2;
    parameter L     = 124;
    parameter NSTEP = 20000;
    parameter GAP   = 1;          // 0: every slot valid, 1: random, 2: bursts
    parameter LAT   = 20;
    parameter SEED  = 1;
    localparam C = (ARCH == 2) ? 2 : 1;

    reg clk = 0;
    always #1 clk = ~clk;

    reg [7:0] stim0 [0:NSTEP-1], stim1 [0:NSTEP-1];
    reg       expd0 [0:NSTEP-1], expd1 [0:NSTEP-1];
    reg [1023:0] pre;
    integer nexp;

    reg        rst = 1, in_valid = 0;
    reg [3:0]  in_s0 = 0, in_s1 = 0;
    wire       out_valid, out_bit;
    hsv_core #(.ARCH(ARCH), .L(L)) dut (.clk(clk), .rst(rst), .in_valid(in_valid),
        .in_s0(in_s0), .in_s1(in_s1), .out_valid(out_valid), .out_bit(out_bit));

    integer cyc = 0, nin [0:1], lane, i, seed, burst = 0;
    integer checked = 0, bad = 0, vbad = 0, done = 0;
    // what was driven LAT clocks ago
    reg        dv [0:63];
    integer    dl [0:63], dn [0:63];
    reg go, eb;
    reg [7:0] sv;

    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "vec";
        $readmemh({pre, "_stim0.hex"}, stim0);
        $readmemh({pre, "_exp0.hex"},  expd0);
        if (C > 1) begin
            $readmemh({pre, "_stim1.hex"}, stim1);
            $readmemh({pre, "_exp1.hex"},  expd1);
        end
        nexp = (NSTEP / L - 2) * L;
        nin[0] = 0; nin[1] = 0; seed = SEED;
        for (i = 0; i < 64; i = i + 1) dv[i] = 0;
        repeat (40) @(posedge clk);
        rst <= 0;
    end

    always @(posedge clk) begin
        cyc <= cyc + 1;
        lane = cyc % C;
        // ---- drive
        go = 0;
        if (!rst && nin[lane] < NSTEP) begin
            if (GAP == 0) go = 1;
            else if (GAP == 1) go = ($random(seed) & 1);
            else begin
                if (burst == 0) burst = ($random(seed) % 600);     // signed: negative = idle run
                go = (burst > 0);
                if (burst > 0) burst = burst - 1; else if (burst < 0) burst = burst + 1;
            end
        end
        in_valid <= go;
        if (go) begin
            sv = lane ? stim1[nin[lane]] : stim0[nin[lane]];
            in_s0 <= sv[7:4];
            in_s1 <= sv[3:0];
        end else begin
            in_s0 <= $random(seed); in_s1 <= $random(seed);
        end
        for (i = 63; i > 0; i = i - 1) begin dv[i] = dv[i-1]; dl[i] = dl[i-1]; dn[i] = dn[i-1]; end
        dv[0] = go; dl[0] = lane; dn[0] = nin[lane];
        if (go) nin[lane] = nin[lane] + 1;
        // ---- check (the output seen now belongs to the input driven LAT+1 edges ago)
        if (!rst) begin
            if (out_valid !== (dv[LAT+1] && dn[LAT+1] >= 4*L-1)) begin
                vbad = vbad + 1;
                if (vbad < 10) $display("out_valid %b unexpected at cycle %0d (step %0d of lane %0d, valid %b)",
                                        out_valid, cyc, dn[LAT+1], dl[LAT+1], dv[LAT+1]);
            end
            if (out_valid && dv[LAT+1] && dn[LAT+1] - (4*L-1) < nexp) begin
                checked = checked + 1;
                eb = dl[LAT+1] ? expd1[dn[LAT+1] - (4*L-1)] : expd0[dn[LAT+1] - (4*L-1)];
                if (out_bit !== eb) begin
                    bad = bad + 1;
                    if (bad < 10) $display("MISMATCH lane %0d bit %0d: got %b", dl[LAT+1], dn[LAT+1] - (4*L-1), out_bit);
                end
            end
        end
        if (nin[0] >= NSTEP && (C == 1 || nin[1] >= NSTEP)) done = done + 1;
        if (done > 100) begin
            $display("RESULT ARCH=%0d GAP=%0d: %0d bits checked, %0d mismatches, %0d out_valid errors -> %s",
                     ARCH, GAP, checked, bad, vbad, (bad == 0 && vbad == 0 && checked > 0) ? "PASS" : "FAIL");
            $finish;
        end
    end
endmodule
