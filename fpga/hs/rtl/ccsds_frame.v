// =============================================================================
// ccsds_frame.v -- frame-level blocks of the CCSDS 131.0-B receive chain
//
//   ccsds_fsync   attached sync marker search on the decoded bit stream,
//                 byte alignment, polarity
//   ccsds_derand  pseudo-randomiser removal
//   hsv_afifo     small two-clock FIFO (fast decoder clock -> byte clock)
//   ccsds_ilv     Reed-Solomon symbol (de)interleaver, depth 1..8
//
// All streams are valid-only (no back-pressure): {valid, first, last, byte}.
// =============================================================================
`default_nettype none

// -----------------------------------------------------------------------------
// ccsds_fsync
//
// Looks for the 32-bit marker 1ACFFC1D in the bit stream, in both polarities
// (a BPSK receiver may lock half a turn off; the 171/133 code is transparent,
// so the decoded data are then inverted, and so is the marker), with up to
// tol bit errors. frame_bytes is the number of bytes between two markers.
//
//   SEARCH --marker--> CHECK --marker where expected--> LOCK
//   CHECK: a miss goes straight back to SEARCH.
//   LOCK:  the frame boundary free-wheels; MISS consecutive misses -> SEARCH.
//
// Bytes are given out from the first marker on (lock tells how much to trust
// them), most significant bit first, polarity corrected. The marker itself is
// not given out. The comparison is pipelined (three clocks) and the bits are
// delayed alongside, so there is no limit on how close in_valid pulses are.
// -----------------------------------------------------------------------------
module ccsds_fsync #(
    parameter LW   = 11,           // width of the frame length
    parameter MISS = 3             // markers missed in a row before the search starts again
) (
    input  wire          clk,
    input  wire          rst,
    input  wire [LW-1:0] frame_bytes,
    input  wire [1:0]    tol,
    input  wire          in_valid,
    input  wire          in_bit,
    output reg           out_valid = 1'b0,
    output reg           out_first = 1'b0,
    output reg           out_last  = 1'b0,
    output reg  [7:0]    out_byte  = 8'd0,
    output reg           lock = 1'b0,       // marker confirmed at least twice
    output reg           inv  = 1'b0,       // stream is inverted
    output reg           hit  = 1'b0,       // pulse: marker where expected (or first found)
    output reg           miss = 1'b0        // pulse: no marker where expected
);
    localparam [31:0] ASM = 32'h1ACFFC1D;
    localparam S_SEARCH = 2'd0, S_CHECK = 2'd1, S_LOCK = 2'd2;

    // ---- marker comparison: number of differing bits, three clocks
    reg [31:0] sh = 32'd0;
    reg        v0 = 1'b0, v1 = 1'b0, v2 = 1'b0, v3 = 1'b0;
    reg        b0 = 1'b0, b1 = 1'b0, b2 = 1'b0, b3 = 1'b0;
    reg [2:0]  pa [0:5];
    reg [4:0]  pb0 = 5'd0, pb1 = 5'd0;
    reg [5:0]  pc = 6'd0;
    reg        m_n = 1'b0, m_i = 1'b0;
    wire [35:0] x = {4'd0, sh ^ ASM};
    function [2:0] cnt6;
        input [5:0] a;
        begin cnt6 = {2'b00, a[0]} + a[1] + a[2] + a[3] + a[4] + a[5]; end
    endfunction
    integer i;
    initial for (i = 0; i < 6; i = i + 1) pa[i] = 3'd0;
    always @(posedge clk) begin
        if (in_valid) sh <= {sh[30:0], in_bit};
        v0 <= in_valid & ~rst; b0 <= in_bit;
        // 1: six counts of six bits
        for (i = 0; i < 6; i = i + 1) pa[i] <= cnt6(x[6*i +: 6]);
        v1 <= v0 & ~rst; b1 <= b0;
        // 2: two partial sums
        pb0 <= {2'b00, pa[0]} + pa[1] + pa[2];
        pb1 <= {2'b00, pa[3]} + pa[4] + pa[5];
        v2 <= v1 & ~rst; b2 <= b1;
        // 3: decision
        pc  <= {1'b0, pb0} + {1'b0, pb1};
        v3  <= v2 & ~rst; b3 <= b2;
    end
    // one more clock for the compare with tol
    reg v4 = 1'b0, b4 = 1'b0;
    always @(posedge clk) begin
        m_n <= (pc <= {4'd0, tol});
        m_i <= (pc >= 6'd32 - {4'd0, tol});
        v4  <= v3 & ~rst; b4 <= b3;
    end

    // ---- framing, on the delayed bit stream (v4, b4, m_n, m_i)
    reg [1:0]    st = S_SEARCH;
    reg          in_asm = 1'b0;        // inside the 32 marker bits
    reg [4:0]    acnt = 5'd0;
    reg [2:0]    bcnt = 3'd0;
    reg [LW-1:0] rem = {LW{1'b0}};     // bytes left after the current one
    reg          first = 1'b0;
    reg [6:0]    byt = 7'd0;
    reg [2:0]    mcnt = 3'd0;
    wire         m_same = inv ? m_i : m_n;
    // The comparisons are registers, so that a decision is two LUTs deep. The
    // bit counters' flags are made together with the count. rem and mcnt
    // change at the end of a byte or marker and are looked at 8 bits later at
    // the earliest: they are counted a clock late (rem_ld .. mc_inc) and their
    // flags are another clock behind.
    reg          bcnt7 = 1'b0, acnt31 = 1'b0;
    reg          last_byte = 1'b0, last_miss = 1'b0;
    reg [LW-1:0] fb_m1 = {LW{1'b0}};
    reg          rem_ld = 1'b0, rem_dec = 1'b0, mc_clr = 1'b0, mc_inc = 1'b0;
    always @(posedge clk) begin
        fb_m1     <= frame_bytes - 1'b1;
        rem_ld    <= v4 & ((st == S_SEARCH) ? (m_n | m_i) : (in_asm & acnt31));
        rem_dec   <= v4 & (st != S_SEARCH) & ~in_asm & bcnt7;
        if (rem_ld)       rem <= fb_m1;
        else if (rem_dec) rem <= rem - 1'b1;
        mc_clr    <= v4 & ((st == S_SEARCH) | (in_asm & acnt31 & m_same));
        mc_inc    <= v4 & (st == S_LOCK) & in_asm & acnt31 & ~m_same;
        if (mc_clr)       mcnt <= 3'd0;
        else if (mc_inc)  mcnt <= mcnt + 3'd1;
        last_byte <= (rem == {LW{1'b0}});
        last_miss <= (mcnt == MISS - 1);
    end

    always @(posedge clk) begin
        out_valid <= 1'b0; hit <= 1'b0; miss <= 1'b0;
        if (rst) begin
            st <= S_SEARCH; lock <= 1'b0; inv <= 1'b0; in_asm <= 1'b0;
        end else if (v4) begin
            if (st == S_SEARCH) begin
                if (m_n | m_i) begin
                    inv <= m_i; st <= S_CHECK; hit <= 1'b1;
                    in_asm <= 1'b0; bcnt <= 3'd0; bcnt7 <= 1'b0; first <= 1'b1;
                end
            end else if (!in_asm) begin
                byt  <= {byt[5:0], b4 ^ inv};
                bcnt <= bcnt + 3'd1;
                bcnt7 <= (bcnt == 3'd6);
                if (bcnt7) begin
                    out_valid <= 1'b1; out_byte <= {byt, b4 ^ inv};
                    out_first <= first; out_last <= last_byte;
                    first <= 1'b0;
                    if (last_byte) begin in_asm <= 1'b1; acnt <= 5'd0; acnt31 <= 1'b0; end
                end
            end else begin
                acnt <= acnt + 5'd1;
                acnt31 <= (acnt == 5'd30);
                if (acnt31) begin
                    in_asm <= 1'b0; bcnt <= 3'd0; bcnt7 <= 1'b0; first <= 1'b1;
                    if (m_same) begin
                        hit <= 1'b1; st <= S_LOCK; lock <= 1'b1;
                    end else begin
                        miss <= 1'b1;
                        if (st == S_CHECK || last_miss) begin
                            st <= S_SEARCH; lock <= 1'b0;
                        end
                    end
                end
            end
        end
    end
endmodule

// -----------------------------------------------------------------------------
// ccsds_derand: h(x) = x^8 + x^7 + x^5 + x^3 + 1, all ones at the first byte
// of every frame (sequence FF 48 0E C0 ...). en = 0 passes the bytes through.
// One clock.
// -----------------------------------------------------------------------------
module ccsds_derand (
    input  wire       clk,
    input  wire       en,
    input  wire       in_valid,
    input  wire       in_first,
    input  wire       in_last,
    input  wire [7:0] in_byte,
    output reg        out_valid = 1'b0,
    output reg        out_first = 1'b0,
    output reg        out_last  = 1'b0,
    output reg  [7:0] out_byte  = 8'd0
);
    function [7:0] lfsr8(input [7:0] s);   // eight steps (as src/ccsds_tx.v)
        integer k;
        reg [7:0] t;
        begin
            t = s;
            for (k = 0; k < 8; k = k + 1) t = {t[6:0], t[0] ^ t[2] ^ t[4] ^ t[7]};
            lfsr8 = t;
        end
    endfunction
    reg  [7:0] l = 8'hFF;
    wire [7:0] cur = in_first ? 8'hFF : l;
    always @(posedge clk) begin
        out_valid <= in_valid; out_first <= in_first; out_last <= in_last;
        if (in_valid) begin
            out_byte <= in_byte ^ (en ? cur : 8'h00);
            l <= lfsr8(cur);
        end
    end
endmodule

// -----------------------------------------------------------------------------
// hsv_afifo: two-clock FIFO, 2^AW - 1 entries in distributed RAM, Gray pointers.
// The writer has no back-pressure: a word written while full is dropped and
// ovf pulses. The reader gets every word as soon as it has crossed
// (rd_valid for one rclk per word).
// -----------------------------------------------------------------------------
module hsv_afifo #(
    parameter DW = 10,
    parameter AW = 4
) (
    input  wire          wclk,
    input  wire          wrst,
    input  wire          wr_en,
    input  wire [DW-1:0] wr_data,
    output reg           ovf = 1'b0,
    input  wire          rclk,
    input  wire          rrst,
    output reg           rd_valid = 1'b0,
    output reg  [DW-1:0] rd_data = {DW{1'b0}}
);
    (* ram_style = "distributed" *) reg [DW-1:0] mem [0:(1<<AW)-1];
    reg [AW:0] wbin = {(AW+1){1'b0}}, wgray = {(AW+1){1'b0}};
    reg [AW:0] rbin = {(AW+1){1'b0}}, rgray = {(AW+1){1'b0}};
    (* ASYNC_REG = "true" *) reg [AW:0] rg1 = {(AW+1){1'b0}}, rg2 = {(AW+1){1'b0}};   // read pointer in wclk
    (* ASYNC_REG = "true" *) reg [AW:0] wg1 = {(AW+1){1'b0}}, wg2 = {(AW+1){1'b0}};   // write pointer in rclk
    // The full flag is a register (the write enable of the RAM is one LUT
    // behind wr_en). It is made from the fill of the clock before, so it
    // goes up one entry early: 2^AW - 1 entries are usable.
    function [AW:0] g2b(input [AW:0] gr);
        integer i;
        begin
            g2b[AW] = gr[AW];
            for (i = AW - 1; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ gr[i];
        end
    endfunction
    localparam [AW:0] NEARLY = (1 << AW) - 1;
    reg  [AW:0] rbin_s = {(AW+1){1'b0}};
    reg         full_r = 1'b0;
    wire [AW:0] wbin_n = wbin + 1'b1;
    wire [AW:0] fill   = wbin - rbin_s;
    wire        do_wr  = wr_en & ~full_r;
    always @(posedge wclk) begin
        rg1 <= rgray; rg2 <= rg1;
        rbin_s <= g2b(rg2);
        full_r <= (fill >= NEARLY);
        ovf    <= wr_en & full_r & ~wrst;
        if (wrst) begin
            wbin <= {(AW+1){1'b0}}; wgray <= {(AW+1){1'b0}};
        end else if (do_wr) begin
            wbin  <= wbin_n;
            wgray <= wbin_n ^ (wbin_n >> 1);
        end
        if (do_wr) mem[wbin[AW-1:0]] <= wr_data;      // (not gated by the reset: timing)
    end
    wire [AW:0] rbin_n = rbin + 1'b1;
    wire        empty  = (rgray == wg2);
    always @(posedge rclk) begin
        wg1 <= wgray; wg2 <= wg1;
        rd_valid <= 1'b0;
        if (rrst) begin
            rbin <= {(AW+1){1'b0}}; rgray <= {(AW+1){1'b0}};
        end else if (!empty) begin
            rd_data  <= mem[rbin[AW-1:0]];
            rd_valid <= 1'b1;
            rbin  <= rbin_n;
            rgray <= rbin_n ^ (rbin_n >> 1);
        end
    end
endmodule

// -----------------------------------------------------------------------------
// ccsds_ilv: Reed-Solomon symbol interleaving, depth I = 1..8 (depth input,
// static). A block is I codewords of CWLEN bytes; on the channel byte k of the
// block belongs to codeword k mod I.
//
//   DEINT = 1  in: block in channel order (first marks byte 0).
//              out: the I codewords one after the other, out_first with the
//              first byte of each codeword, out_cw = codeword number,
//              out_last with the last byte of the block.
//   DEINT = 0  in: codewords one after the other (first marks the first byte
//              of codeword 0), out: the block in channel order.
//
// The block is written into one half of a RAM ({codeword, position} is the
// address) and read from there, one byte per clock without gaps, as soon as
// it is complete, while the next block goes to the other half. The input may
// therefore not deliver a block faster than the output plays one out (true by
// a wide margin behind the convolutional decoder), and bytes of an incomplete
// block are dropped at the next first. go = 0 puts the start of a block's
// playback off (pend: one is waiting, busy: one is being played), for two
// deinterleavers in front of one decoder; tie it to 1 otherwise.
// -----------------------------------------------------------------------------
module ccsds_ilv #(
    parameter DEINT = 1,
    parameter CWLEN = 255
) (
    input  wire       clk,
    input  wire       rst,
    input  wire [3:0] depth,       // 1..8
    input  wire       in_valid,
    input  wire       in_first,
    input  wire [7:0] in_byte,
    input  wire       go,
    output wire       pend,
    output wire       busy,
    output reg        out_valid = 1'b0,
    output reg        out_first = 1'b0,
    output reg        out_last  = 1'b0,
    output reg  [2:0] out_cw    = 3'd0,
    output reg  [7:0] out_byte  = 8'd0
);
    localparam [7:0] LASTPOS = CWLEN - 1;
    (* ram_style = "block" *) reg [7:0] mem [0:4095];
    wire [2:0] dm1 = depth[2:0] - 3'd1;

    // ---- write side
    reg        wpage = 1'b0, wact = 1'b0;
    reg [2:0]  wcw = 3'd0;
    reg [7:0]  wpos = 8'd0;
    wire [2:0] wcw_c  = in_first ? 3'd0 : wcw;
    wire [7:0] wpos_c = in_first ? 8'd0 : wpos;
    wire       w_ok   = in_valid & (in_first | wact);
    wire       w_cw_last  = (wcw_c == dm1);
    wire       w_pos_last = (wpos_c == LASTPOS);
    wire       w_done = w_ok & w_cw_last & w_pos_last;
    reg        start = 1'b0, rpage_n = 1'b0;
    always @(posedge clk) begin
        start <= 1'b0;
        if (rst) begin
            wact <= 1'b0; wpage <= 1'b0;
        end else if (w_ok) begin
            mem[{wpage, wcw_c, wpos_c}] <= in_byte;
            wact <= ~w_done;
            if (DEINT != 0) begin            // channel order: codeword counter runs fastest
                wcw  <= w_cw_last ? 3'd0 : wcw_c + 3'd1;
                wpos <= w_cw_last ? wpos_c + 8'd1 : wpos_c;
            end else begin                   // codeword order: position runs fastest
                wpos <= w_pos_last ? 8'd0 : wpos_c + 8'd1;
                wcw  <= w_pos_last ? wcw_c + 3'd1 : wcw_c;
            end
            if (w_done) begin start <= 1'b1; rpage_n <= wpage; wpage <= ~wpage; end
        end
    end

    // ---- read side
    reg        ract = 1'b0, rpage = 1'b0, wait_r = 1'b0;
    assign     pend = start | wait_r;
    assign     busy = ract;
    reg [2:0]  rcw = 3'd0;
    reg [7:0]  rpos = 8'd0;
    wire       r_cw_last  = (rcw == dm1);
    wire       r_pos_last = (rpos == LASTPOS);
    reg        v1 = 1'b0, f1 = 1'b0, l1 = 1'b0;
    reg [2:0]  c1 = 3'd0;
    reg [7:0]  q = 8'd0;
    always @(posedge clk) begin
        wait_r <= pend & ~go & ~rst;
        if (rst) ract <= 1'b0;
        else if (pend & go) begin
            ract <= 1'b1; rpage <= rpage_n; rcw <= 3'd0; rpos <= 8'd0;
        end else if (ract) begin
            if (DEINT != 0) begin            // codeword after codeword
                rpos <= r_pos_last ? 8'd0 : rpos + 8'd1;
                rcw  <= r_pos_last ? rcw + 3'd1 : rcw;
            end else begin
                rcw  <= r_cw_last ? 3'd0 : rcw + 3'd1;
                rpos <= r_cw_last ? rpos + 8'd1 : rpos;
            end
            if (r_cw_last & r_pos_last) ract <= 1'b0;
        end
        q  <= mem[{rpage, rcw, rpos}];
        v1 <= ract & ~rst;
        f1 <= (DEINT != 0) ? (rpos == 8'd0) : (rpos == 8'd0 && rcw == 3'd0);
        l1 <= r_cw_last & r_pos_last;
        c1 <= rcw;
        out_valid <= v1; out_first <= f1; out_last <= l1; out_cw <= c1; out_byte <= q;
    end
endmodule

`default_nettype wire
