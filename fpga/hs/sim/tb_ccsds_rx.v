// ccsds_rx against chain_ref.py (chain): noisy channel symbols of two streams
// of CCSDS frames in, the frames' data bytes out.
//
// A frame that comes out must be one of the frames sent, and from the first
// one that matches on, every later frame must come out, in order and without
// out_fail. (Frames sent before node and frame sync are reached are lost;
// what comes out before the first match is counted as "early".)
`timescale 1ns/1ps
module tb_ccsds_rx;
    parameter ARCH  = 2;
    parameter SHARE = 0;           // one Reed-Solomon decoder for both streams
    parameter NSYM  = 400000;
    parameter NBYTE = 40000;
    parameter FLEN  = 223;         // data bytes per frame out
    localparam C = (ARCH == 2) ? 2 : 1;
    reg clk = 0, bclk = 0, rst = 1, brst = 1;
    always #1 clk = ~clk;
    always #2.7 bclk = ~bclk;

    reg [3:0] stim0 [0:NSYM-1], stim1 [0:NSYM-1];
    reg [7:0] exp0 [0:NBYTE-1], exp1 [0:NBYTE-1];
    reg [7:0] buf0 [0:2047], buf1 [0:2047];
    reg [1023:0] pre;
    integer ns [0:1], nf [0:1], k [0:1], fidx [0:1], blen [0:1], good [0:1], bad [0:1], early [0:1], fails [0:1];
    integer cws [0:1], cwfail [0:1], nerr [0:1], ovfs [0:1], slips [0:1], nwin [0:1], lastmis [0:1];
    integer i, j, s, m, seed = 3, gapm, rate, depth, thresh, rs, fbytes, autos;

    reg  [2:0]  cfg_rate;
    reg  [12:0] cfg_thresh;
    reg  [10:0] cfg_fb;
    reg  [3:0]  cfg_depth;
    reg         cfg_rs, cfg_auto;
    reg         in_valid = 0;
    reg  [3:0]  in_sym = 0;
    wire        in_slot, ns_valid, ns_bad, ns_slip;
    wire [12:0] ns_mis;
    wire [1:0]  st_lock, st_inv, st_ovf, out_valid, out_first, out_last, out_fail, cw_valid, cw_fail;
    wire [15:0] out_byte;
    wire [9:0]  cw_nerr;
    ccsds_rx #(.ARCH(ARCH), .RS_SHARE(SHARE)) dut (
        .clk(clk), .rst(rst), .bclk(bclk), .brst(brst),
        .cfg_rate(cfg_rate), .cfg_inv_c2(cfg_rate == 3'd0), .cfg_auto(cfg_auto), .cfg_thresh(cfg_thresh),
        .cfg_frame_bytes(cfg_fb), .cfg_tol(2'd2), .cfg_derand(1'b1), .cfg_rs(cfg_rs),
        .cfg_depth(cfg_depth), .cfg_dual(1'b1),
        .in_slot(in_slot), .in_valid(in_valid), .in_sym(in_sym), .in_slip(1'b0),
        .st_lock(st_lock), .st_inv(st_inv), .ns_valid(ns_valid), .ns_bad(ns_bad), .ns_mis(ns_mis),
        .ns_slip(ns_slip), .st_ovf(st_ovf),
        .out_valid(out_valid), .out_first(out_first), .out_last(out_last), .out_byte(out_byte),
        .out_fail(out_fail), .cw_valid(cw_valid), .cw_fail(cw_fail), .cw_nerr(cw_nerr));

    always @(posedge clk) begin
        for (s = 0; s < 2; s = s + 1) if (st_ovf[s]) ovfs[s] = ovfs[s] + 1;
        if (ns_slip)  slips[in_slot] = slips[in_slot] + 1;
        if (ns_valid) begin nwin[in_slot] = nwin[in_slot] + 1; lastmis[in_slot] = ns_mis; end
    end

    // does the frame in the buffer of stream s equal frame f?
    function integer same(input integer st, input integer f);
        integer q;
        begin
            same = 1;
            for (q = 0; q < FLEN; q = q + 1)
                if ((st ? buf1[q] : buf0[q]) !== (st ? exp1[f * FLEN + q] : exp0[f * FLEN + q])) same = 0;
        end
    endfunction

    always @(posedge bclk) begin
        for (s = 0; s < C; s = s + 1) begin
            if (cw_valid[s]) begin
                cws[s] = cws[s] + 1;
                if (cw_fail[s]) cwfail[s] = cwfail[s] + 1;
                nerr[s] = nerr[s] + cw_nerr[5*s +: 5];
            end
            if (out_valid[s]) begin
                if (out_first[s]) blen[s] = 0;
                if (blen[s] < 2048) begin
                    if (s) buf1[blen[s]] = out_byte[15:8]; else buf0[blen[s]] = out_byte[7:0];
                end
                blen[s] = blen[s] + 1;
                if (out_last[s]) begin
                    m = -1;
                    if (blen[s] == FLEN) begin
                        if (fidx[s] >= 0 && fidx[s] < nf[s] && same(s, fidx[s])) m = fidx[s];
                        else for (j = 0; j < nf[s]; j = j + 1) if (m < 0 && same(s, j)) m = j;
                    end
                    if (m >= 0 && (fidx[s] < 0 || m == fidx[s])) begin
                        good[s] = good[s] + 1;
                        if (out_fail[s]) fails[s] = fails[s] + 1;
                        if (fidx[s] < 0) $display("  stream %0d: first frame out is frame %0d (lock %b inv %b)", s, m, st_lock[s], st_inv[s]);
                        fidx[s] = m + 1;
                    end else if (fidx[s] < 0) early[s] = early[s] + 1;
                    else begin
                        bad[s] = bad[s] + 1;
                        $display("  stream %0d: frame after %0d wrong (length %0d, matches %0d, fail %b)", s, fidx[s] - 1, blen[s], m, out_fail[s]);
                        if (m >= 0) fidx[s] = m + 1;
                    end
                end
            end
        end
    end

    reg ok;
    initial begin
        if (!$value$plusargs("pre=%s", pre)) pre = "ch";
        if (!$value$plusargs("gap=%d", gapm)) gapm = 0;
        if (!$value$plusargs("rate=%d", rate)) rate = 0;
        if (!$value$plusargs("depth=%d", depth)) depth = 1;
        if (!$value$plusargs("thresh=%d", thresh)) thresh = 500;
        if (!$value$plusargs("rs=%d", rs)) rs = 1;
        if (!$value$plusargs("auto=%d", autos)) autos = 1;
        fbytes = rs ? 255 * depth : FLEN;
        cfg_rate = rate; cfg_thresh = thresh; cfg_fb = fbytes; cfg_depth = depth; cfg_rs = rs; cfg_auto = autos;
        for (i = 0; i < NSYM; i = i + 1) begin stim0[i] = 4'hx; stim1[i] = 4'hx; end
        for (i = 0; i < NBYTE; i = i + 1) begin exp0[i] = 8'hxx; exp1[i] = 8'hxx; end
        $readmemh({pre, "_s0.hex"}, stim0); $readmemh({pre, "_s1.hex"}, stim1);
        $readmemh({pre, "_x0.hex"}, exp0);  $readmemh({pre, "_x1.hex"}, exp1);
        for (s = 0; s < 2; s = s + 1) begin
            k[s] = 0; fidx[s] = -1; blen[s] = 0; good[s] = 0; bad[s] = 0; early[s] = 0; fails[s] = 0;
            cws[s] = 0; cwfail[s] = 0; nerr[s] = 0; ovfs[s] = 0; slips[s] = 0; nwin[s] = 0; lastmis[s] = 0;
        end
        ns[0] = 0; while (ns[0] < NSYM && stim0[ns[0]] !== 4'hx) ns[0] = ns[0] + 1;
        ns[1] = 0; while (ns[1] < NSYM && stim1[ns[1]] !== 4'hx) ns[1] = ns[1] + 1;
        i = 0; while (i < NBYTE && exp0[i] !== 8'hxx) i = i + 1; nf[0] = i / FLEN;
        i = 0; while (i < NBYTE && exp1[i] !== 8'hxx) i = i + 1; nf[1] = i / FLEN;
        if (C == 1) begin ns[1] = 0; nf[1] = 0; end
        repeat (40) @(posedge clk);
        rst <= 0; brst <= 0;
        repeat (4) @(posedge clk);
        while (k[0] < ns[0] || k[1] < ns[1]) begin
            @(posedge clk);
            s = (C == 2) ? !in_slot : 0;           // stream of the clock being driven
            if (k[s] < ns[s] && (gapm == 0 || ($random(seed) & gapm) != 0)) begin
                in_valid <= 1;
                in_sym   <= s ? stim1[k[s]] : stim0[k[s]];
                k[s] = k[s] + 1;
            end else in_valid <= 0;
        end
        @(posedge clk); in_valid <= 0;
        repeat (255 * 8 * 6 + 3000) @(posedge bclk);
        ok = 1;
        for (s = 0; s < C; s = s + 1) begin
            $display("stream %0d: %0d symbols, %0d slips, %0d windows (last mis %0d), lock %b inv %b; frames: %0d sent, %0d early, %0d good in order (last %0d), %0d wrong, %0d flagged; codewords %0d, failed %0d, symbols corrected %0d; fifo overflows %0d",
                     s, ns[s], slips[s], nwin[s], lastmis[s], st_lock[s], st_inv[s], nf[s], early[s], good[s], fidx[s] - 1, bad[s], fails[s],
                     cws[s], cwfail[s], nerr[s], ovfs[s]);
            if (bad[s] != 0 || fails[s] != 0 || good[s] < 2 || fidx[s] != nf[s] || ovfs[s] != 0) ok = 0;
        end
        $display("RESULT chain ARCH=%0d share=%0d rate=%0d rs=%0d depth=%0d gap=%0d -> %s", ARCH, SHARE, rate, rs, depth, gapm, ok ? "PASS" : "FAIL");
        $finish;
    end
endmodule
