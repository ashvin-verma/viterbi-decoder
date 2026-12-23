// hsv_depunc -> hsv_core -> hsv_nodesync, against chain_ref.py (sync).
//
//   +auto=0  slips as scripted in the stimulus; the depunctured steps are
//            compared with the model, and the node sync monitor's counts are
//            printed (what an aligned / misaligned stream looks like).
//   +auto=1  slips from hsv_nodesync; the decoded bits must end up as the
//            PRBS-31 that was sent (checked the self-synchronising way: three
//            check errors per bit error, every other check when out of sync;
//            passes below one in eight over the bits after +tail).
`timescale 1ns/1ps
module tb_hsv_sync;
    parameter ARCH = 2;
    parameter NMAX = 400000;
    parameter WL   = 12;
    localparam C = (ARCH == 2) ? 2 : 1;
    reg clk = 0, rst = 1;
    always #1 clk = ~clk;

    reg [4:0] stim [0:1][0:NMAX-1];
    reg [7:0] expd [0:1][0:NMAX-1];
    reg [4:0] stim0 [0:NMAX-1], stim1 [0:NMAX-1];
    reg [7:0] expd0 [0:NMAX-1], expd1 [0:NMAX-1];
    reg [1023:0] pre;
    integer ns [0:1], ne [0:1], k [0:1], g [0:1], bad [0:1], nslip [0:1], nwin [0:1];
    integer nbit [0:1], perr [0:1], perr_tail [0:1], lastslip [0:1], misacc [0:1], mismin [0:1], mismax [0:1];
    reg [30:0] hist [0:1];
    integer i, s, cyc = 0, seed = 11, gapm, auto, rate, thresh, tail;

    reg        in_valid = 0, slip_tb = 0;
    reg [3:0]  in_sym = 0;
    wire       dp_v, o_v, o_b, ns_slip, st_v, st_bad;
    wire [3:0] dp_s0, dp_s1;
    wire [WL:0] st_mis;
    reg  [2:0] rate_r;
    reg        auto_r;
    reg  [WL:0] thresh_r;
    hsv_depunc #(.C(C)) u_dp (.clk(clk), .rst(rst), .rate(rate_r), .inv_c2(rate_r == 3'd0),
        .in_valid(in_valid), .in_sym(in_sym), .slip(auto_r ? ns_slip : slip_tb),
        .out_valid(dp_v), .out_s0(dp_s0), .out_s1(dp_s1));
    hsv_core #(.ARCH(ARCH)) u_core (.clk(clk), .rst(rst), .in_valid(dp_v), .in_s0(dp_s0), .in_s1(dp_s1),
        .out_valid(o_v), .out_bit(o_b));
    hsv_nodesync #(.C(C), .WL(WL)) u_ns (.clk(clk), .rst(rst), .auto(auto_r), .thresh(thresh_r),
        .in_valid(dp_v), .in_s0(dp_s0), .in_s1(dp_s1), .dec_valid(o_v), .dec_bit(o_b),
        .slip(ns_slip), .st_valid(st_v), .st_bad(st_bad), .st_mis(st_mis));

    wire [7:0] e_now0 = expd0[g[0]], e_now1 = expd1[g[1]];
    reg pe;
    always @(posedge clk) begin
        cyc <= cyc + 1;
        s = cyc % C;                       // stream of the cycle that just ended
        if (dp_v && !auto_r) begin
            if ({dp_s0, dp_s1} !== (s ? e_now1 : e_now0) || g[s] >= ne[s]) begin
                bad[s] = bad[s] + 1;
                if (bad[s] < 5) $display("stream %0d step %0d: got %h expected %h", s, g[s], {dp_s0, dp_s1}, s ? e_now1 : e_now0);
            end
            g[s] = g[s] + 1;
        end
        if (o_v) begin
            pe = o_b ^ hist[s][27] ^ hist[s][30];
            hist[s] = {hist[s][29:0], o_b};
            nbit[s] = nbit[s] + 1;
            if (nbit[s] > 31 && pe) begin
                perr[s] = perr[s] + 1;
                if (nbit[s] > tail) perr_tail[s] = perr_tail[s] + 1;
            end
        end
        if (ns_slip && auto_r) begin nslip[s] = nslip[s] + 1; lastslip[s] = nbit[s]; end
        if (st_v) begin
            nwin[s] = nwin[s] + 1;
            if (nwin[s] > 1) begin
                misacc[s] = misacc[s] + st_mis;
                if (st_mis < mismin[s]) mismin[s] = st_mis;
                if (st_mis > mismax[s]) mismax[s] = st_mis;
            end
            if ($test$plusargs("trace")) $display("  stream %0d window %0d: mis %0d bad %b", s, nwin[s], st_mis, st_bad);
        end
    end

    reg ok;
    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "sy";
        if (!$value$plusargs("gap=%d", gapm)) gapm = 0;
        if (!$value$plusargs("auto=%d", auto)) auto = 0;
        if (!$value$plusargs("rate=%d", rate)) rate = 0;
        if (!$value$plusargs("thresh=%d", thresh)) thresh = 600;
        if (!$value$plusargs("tail=%d", tail)) tail = 0;
        rate_r = rate; auto_r = auto; thresh_r = thresh;
        for (i = 0; i < NMAX; i = i + 1) begin stim0[i] = 5'hxx; stim1[i] = 5'hxx; expd0[i] = 8'hxx; expd1[i] = 8'hxx; end
        $readmemh({pre, "_s0.hex"}, stim0); $readmemh({pre, "_s1.hex"}, stim1);
        $readmemh({pre, "_e0.hex"}, expd0); $readmemh({pre, "_e1.hex"}, expd1);
        for (s = 0; s < 2; s = s + 1) begin
            k[s] = 0; g[s] = 0; bad[s] = 0; nslip[s] = 0; nwin[s] = 0; nbit[s] = 0; perr[s] = 0; perr_tail[s] = 0;
            lastslip[s] = 0; hist[s] = 0; misacc[s] = 0; mismin[s] = 1 << 30; mismax[s] = 0;
        end
        ns[0] = 0; while (ns[0] < NMAX && stim0[ns[0]] !== 5'hxx) ns[0] = ns[0] + 1;
        ns[1] = 0; while (ns[1] < NMAX && stim1[ns[1]] !== 5'hxx) ns[1] = ns[1] + 1;
        ne[0] = 0; while (ne[0] < NMAX && expd0[ne[0]] !== 8'hxx) ne[0] = ne[0] + 1;
        ne[1] = 0; while (ne[1] < NMAX && expd1[ne[1]] !== 8'hxx) ne[1] = ne[1] + 1;
        if (C == 1) begin ns[1] = 0; ne[1] = 0; end
        repeat (40) @(posedge clk);
        rst <= 0;
        repeat (4) @(posedge clk);
        while (k[0] < ns[0] || k[1] < ns[1]) begin
            @(posedge clk);
            s = (cyc + 1) % C;             // stream of the cycle being driven
            if (k[s] < ns[s] && (gapm == 0 || ($random(seed) & gapm) != 0)) begin
                in_valid <= 1;
                in_sym   <= s ? stim1[k[s]][3:0] : stim0[k[s]][3:0];
                slip_tb  <= s ? stim1[k[s]][4]   : stim0[k[s]][4];
                k[s] = k[s] + 1;
            end else begin in_valid <= 0; slip_tb <= 0; end
        end
        @(posedge clk); in_valid <= 0; slip_tb <= 0;
        repeat (100) @(posedge clk);
        ok = 1;
        for (s = 0; s < C; s = s + 1) begin
            if (!auto) begin
                $display("stream %0d: %0d symbols, %0d steps of %0d expected, %0d wrong; %0d windows, mis/window min %0d mean %0d max %0d",
                         s, ns[s], g[s], ne[s], bad[s], nwin[s], mismin[s], (nwin[s] > 1) ? misacc[s] / (nwin[s] - 1) : 0, mismax[s]);
                if (bad[s] != 0 || g[s] != ne[s]) ok = 0;
            end else begin
                $display("stream %0d: %0d symbols, %0d bits out, %0d slips (last at bit %0d), %0d windows, PRBS check errors %0d, after bit %0d: %0d",
                         s, ns[s], nbit[s], nslip[s], lastslip[s], nwin[s], perr[s], tail, perr_tail[s]);
                // out of sync every other check fails; in sync three per decoder bit error
                if (perr_tail[s] * 8 > nbit[s] - tail || nbit[s] <= tail) ok = 0;
            end
        end
        $display("RESULT sync ARCH=%0d rate=%0d auto=%0d gap=%0d -> %s", ARCH, rate, auto, gapm, ok ? "PASS" : "FAIL");
        $finish;
    end
endmodule
