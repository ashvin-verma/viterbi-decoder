// =============================================================================
// fb_tx_engine.v -- FPGA-only driver for the chip's CCSDS transmit mode
//
// Companion to viterbi_axi_framebuf.v. It takes the TT pins over from the
// frame controller, runs the transmitter (ui_in[6] = 1) from a 256-byte buffer
// and records every channel symbol the chip puts out. Together with the frame
// controller it can also switch between transmit and decode within a few
// clocks, which a host on the far side of AXI cannot do.
//
// One run:
//   DELAY  TX_DELAY clocks after the start command (a decode started by the
//          same CTRL write runs meanwhile), then the frame controller is
//          stopped (fc_preempt)
//   PRE    2 clocks with ui_in[6] low and the rate code on uio[2:0]: the chip
//          latches the code while its transmitter is off
//   RUN    ui_in[6] high; TX_LEN bytes are offered with byte_valid (ui_in[0])
//          and taken when the chip shows byte_in_ready (uo_out[0])
//   DRAIN  until the transmitter is ready for a byte again and holds no
//          symbol (the Reed-Solomon parity has gone out by then)
//   end    ui_in[6] falls, unless TX_CFG[7] (stay) keeps the transmitter on for
//          another run. With TX_CFG[8] (chain) the frame controller starts a
//          Mode 1 decode on the clock ui_in[6] falls, with no rst_n pulse.
// TX_STOP, if not 0, ends the run and drops ui_in[6] that many clocks after
// it rose, whatever the transmitter is doing.
//
// Registers (offsets in the frame buffer's page 0):
//   0x020 TX_CTRL   W   [0] start a run  [1] abort: ui_in[6] low, engine idle
//                       (CTRL[3] of the frame buffer is another start bit)
//   0x024 TX_CFG    RW  [2:0]   rate code: 0 1/2, 1 2/3, 2 3/4, 3 5/6, 4 7/8
//                       [3]     Reed-Solomon (255,223) on      (ui_in[3])
//                       [4]     randomizer on                  (ui_in[2])
//                       [5]     bypass the conv. encoder       (ui_in[5])
//                       [6]     flag byte 0 as first of frame  (ui_in[1])
//                       [7]     stay in transmit mode after the run
//                       [8]     chain a Mode 1 decode to the end of the run
//                       [23:16] symbol-ready pattern, one bit per clock,
//                               rotating from bit 0 (0x00 means 0xFF: always)
//                       [31:24] idle clocks between bytes
//   0x028 TX_LEN    RW  [8:0]  bytes to send from TX_BUF (0..256)
//   0x02C TX_STATUS RO  [0] busy  [1] done  [2] ui_in[6] is high
//                       [3] capture buffer overflowed  [4] watchdog ended the run
//                       [5] TX_STOP ended the run  [6] a decode was chained
//                       [20:8] symbols captured  [29:21] bytes the chip took
//   0x030 TX_DELAY  RW  [23:0] clocks from the start command to PRE
//   0x034 TX_STOP   RW  [23:0] see above (0 = run to the end)
//   0x038 TX_POST   RO  uo_out at the four rising clock edges after ui_in[6]
//                       fell: [7:0] first edge ... [31:24] fourth
//   0x500-0x5FC TX_BUF  WO  256 bytes, byte i at word i/4, bits 8*(i%4) +: 8
//   0x1000-0x17FC TX_CAP RO 4096 symbols of 4 bits, symbol e at word e/8, bits
//                       4*(e%8) +: 4: {first of ASM (uo_out[4]), single
//                       (uo_out[5]), sym[1] (uo_out[3]), sym[0] (uo_out[2])}
// =============================================================================

`default_nettype none

module fb_tx_engine (
    input  wire        clk,
    input  wire        resetn,
    input  wire        soft_reset,     // CTRL[1] of the frame buffer (level)

    // Register bus, page 0 of the frame buffer
    input  wire        wr_en,          // one clock per write
    input  wire [11:0] wr_addr,
    input  wire [31:0] wr_data,
    input  wire [3:0]  wr_strb,
    input  wire [11:0] rd_addr,
    output reg  [31:0] rd_data,
    input  wire [8:0]  cap_rd_word,    // capture read address, a clock early
    output reg  [31:0] cap_rd_q,

    // Commands, all one clock wide and registered in the frame buffer
    input  wire        start,          // TX_CTRL[0] or CTRL[3]
    input  wire        abort,          // TX_CTRL[1]
    input  wire        fc_trigger,     // the host started a decode (CTRL[0])

    // TT pins
    input  wire [7:0]  tt_uo_out,
    output wire        tx_pin,         // ui_in[6]
    output wire        drive_uio,      // uio_in comes from here (PRE or transmit mode)
    output wire [5:0]  tx_ui,          // ui_in[5:0] while tx_pin is high
    output wire [7:0]  tx_uio,

    // To the frame controller
    output wire        fc_preempt,     // stop: PRE starts on the next clock
    output wire        tx_rise,        // ui_in[6] rises at the end of this clock
    output wire        chain_start     // ui_in[6] falls at the end of this clock: start a decode
);

    localparam [2:0] T_IDLE = 3'd0, T_DELAY = 3'd1, T_PRE = 3'd2, T_RUN = 3'd3, T_DRAIN = 3'd4;

    // ---------------------------------------------------------------- registers
    reg [31:0] cfg;
    reg [8:0]  len;
    reg [23:0] delay_r, stop_r;

    wire [2:0] cfg_rate   = cfg[2:0];
    wire       cfg_rs     = cfg[3];
    wire       cfg_rand   = cfg[4];
    wire       cfg_bypass = cfg[5];
    wire       cfg_first  = cfg[6];
    wire       cfg_stay   = cfg[7];
    wire       cfg_chain  = cfg[8];
    wire [7:0] cfg_pat    = (cfg[23:16] == 8'h00) ? 8'hFF : cfg[23:16];
    wire [7:0] cfg_gap    = cfg[31:24];
    wire [8:0] len_c      = (len > 9'd256) ? 9'd256 : len;

    always @(posedge clk) begin
        if (!resetn) begin
            cfg <= 32'd0; len <= 9'd0; delay_r <= 24'd0; stop_r <= 24'd0;
        end else if (wr_en) begin
            case (wr_addr)
                12'h024: begin
                    if (wr_strb[0]) cfg[7:0]   <= wr_data[7:0];
                    if (wr_strb[1]) cfg[15:8]  <= wr_data[15:8];
                    if (wr_strb[2]) cfg[23:16] <= wr_data[23:16];
                    if (wr_strb[3]) cfg[31:24] <= wr_data[31:24];
                end
                12'h028: len     <= wr_data[8:0];
                12'h030: delay_r <= wr_data[23:0];
                12'h034: stop_r  <= wr_data[23:0];
                default: ;
            endcase
        end
    end

    // ---------------------------------------------------------------- TX buffer
    // Four byte lanes, so that a 32-bit write is one write per memory.
    reg [7:0] buf0 [0:63];
    reg [7:0] buf1 [0:63];
    reg [7:0] buf2 [0:63];
    reg [7:0] buf3 [0:63];
    wire buf_wr = wr_en && (wr_addr[11:8] == 4'h5);
    always @(posedge clk) begin
        if (buf_wr && wr_strb[0]) buf0[wr_addr[7:2]] <= wr_data[7:0];
        if (buf_wr && wr_strb[1]) buf1[wr_addr[7:2]] <= wr_data[15:8];
        if (buf_wr && wr_strb[2]) buf2[wr_addr[7:2]] <= wr_data[23:16];
        if (buf_wr && wr_strb[3]) buf3[wr_addr[7:2]] <= wr_data[31:24];
    end

    // ---------------------------------------------------------------- state
    reg [2:0]  st;
    reg        tx_on;          // ui_in[6]
    reg        valid;          // ui_in[0]
    reg [8:0]  idx;            // next byte to offer = bytes the chip has taken
    reg [23:0] dly;
    reg        pre_cnt;
    reg [7:0]  gap_cnt;
    reg [23:0] on_cnt;         // clocks ui_in[6] has been high, counting this one
    reg [20:0] wdog;
    reg [2:0]  rdy_phase;
    reg [1:0]  quiet;
    reg        done, f_ovf, f_wdog, f_stop, f_chain;
    reg [12:0] cap_n;
    reg [31:0] cap_acc;
    reg [31:0] post;
    reg [2:0]  post_cnt;

    wire in_ready  = tt_uo_out[0];
    wire sym_valid = tt_uo_out[1];
    wire out_ready = cfg_pat[rdy_phase];

    wire [7:0] cur_byte = (idx[1:0] == 2'd0) ? buf0[idx[7:2]] :
                          (idx[1:0] == 2'd1) ? buf1[idx[7:2]] :
                          (idx[1:0] == 2'd2) ? buf2[idx[7:2]] : buf3[idx[7:2]];

    assign tx_pin    = tx_on;
    assign drive_uio = tx_on || (st == T_PRE);
    assign tx_uio    = (st == T_PRE) ? {5'd0, cfg_rate} : cur_byte;
    assign tx_ui     = {cfg_bypass, out_ready, cfg_rs, cfg_rand,
                        cfg_first && valid && (idx == 9'd0), valid};

    wire running   = (st == T_RUN) || (st == T_DRAIN);
    wire stop_hit  = running && (stop_r != 24'd0) && (on_cnt == stop_r);
    wire wdog_hit  = running && wdog[20];
    wire drained   = (st == T_DRAIN) && (quiet == 2'd2);
    wire end_run   = stop_hit || wdog_hit || drained;
    wire fall      = end_run && (stop_hit || wdog_hit || !cfg_stay);

    assign fc_preempt  = (st == T_DELAY) && (dly == 24'd0);
    assign tx_rise     = (st == T_PRE) && !pre_cnt;
    assign chain_start = fall && cfg_chain && !soft_reset && !abort && !fc_trigger;

    wire cap_we = tx_on && sym_valid && out_ready && !cap_n[12];

    // capture word under construction (see the capture RAM below)
    reg [31:0] cap_mem [0:511];
    wire [3:0]  nib = {tt_uo_out[4], tt_uo_out[5], tt_uo_out[3], tt_uo_out[2]};
    wire [31:0] cap_acc_n = (cap_n[2:0] == 3'd0) ? {28'd0, nib}
                          : (cap_acc | ({28'd0, nib} << {cap_n[2:0], 2'b00}));

    always @(posedge clk) begin
        if (!resetn || soft_reset || abort) begin
            st <= T_IDLE; tx_on <= 1'b0; valid <= 1'b0; idx <= 9'd0;
            dly <= 24'd0; pre_cnt <= 1'b0; gap_cnt <= 8'd0; on_cnt <= 24'd0;
            wdog <= 21'd0; rdy_phase <= 3'd0; quiet <= 2'd0;
            if (!resetn) begin
                done <= 1'b0; f_ovf <= 1'b0; f_wdog <= 1'b0; f_stop <= 1'b0; f_chain <= 1'b0;
                cap_n <= 13'd0; cap_acc <= 32'd0; post <= 32'd0; post_cnt <= 3'd0;
            end
        end else begin
            if (tx_on) begin
                on_cnt    <= on_cnt + 24'd1;
                rdy_phase <= rdy_phase + 3'd1;
            end
            if (running) wdog <= wdog + 21'd1;

            // symbols out of the chip
            if (cap_we) begin
                cap_acc <= cap_acc_n;
                cap_n   <= cap_n + 13'd1;
            end else if (tx_on && sym_valid && out_ready)
                f_ovf <= 1'b1;

            // uo_out at the four edges after ui_in[6] fell
            if (post_cnt != 3'd0) begin
                post     <= {tt_uo_out, post[31:8]};
                post_cnt <= post_cnt - 3'd1;
            end

            if (fc_trigger) begin
                // A decode started by the host ends transmit mode. With a start
                // command in the same write the run follows TX_DELAY clocks on.
                if (tx_on) post_cnt <= 3'd4;
                tx_on <= 1'b0; valid <= 1'b0;
                if (start) begin
                    st <= T_DELAY; dly <= delay_r; done <= 1'b0;
                    f_wdog <= 1'b0; f_stop <= 1'b0; f_chain <= 1'b0;
                end else
                    st <= T_IDLE;
            end else case (st)
                T_IDLE: if (start) begin
                    done <= 1'b0; f_wdog <= 1'b0; f_stop <= 1'b0; f_chain <= 1'b0;
                    if (tx_on) begin
                        // transmitter kept on by the run before: carry straight on
                        st <= T_RUN; idx <= 9'd0; valid <= (len_c != 9'd0);
                        gap_cnt <= 8'd0; wdog <= 21'd0; quiet <= 2'd0;
                        cap_n <= 13'd0; f_ovf <= 1'b0;
                    end else begin
                        st <= T_DELAY; dly <= delay_r;
                    end
                end

                T_DELAY: begin
                    if (dly == 24'd0) begin
                        st <= T_PRE; pre_cnt <= 1'b1;
                    end else
                        dly <= dly - 24'd1;
                end

                T_PRE: begin
                    if (pre_cnt)
                        pre_cnt <= 1'b0;
                    else begin
                        st <= T_RUN; tx_on <= 1'b1; idx <= 9'd0; valid <= (len_c != 9'd0);
                        gap_cnt <= 8'd0; on_cnt <= 24'd1; wdog <= 21'd0; rdy_phase <= 3'd0;
                        quiet <= 2'd0; cap_n <= 13'd0; f_ovf <= 1'b0;
                    end
                end

                T_RUN: begin
                    if (idx == len_c)
                        st <= T_DRAIN;                    // nothing (more) to send
                    else if (valid) begin
                        if (in_ready) begin               // taken on this edge
                            idx <= idx + 9'd1;
                            if (idx + 9'd1 == len_c) begin
                                valid <= 1'b0; st <= T_DRAIN; quiet <= 2'd0;
                            end else if (cfg_gap != 8'd0) begin
                                valid <= 1'b0; gap_cnt <= cfg_gap;
                            end
                        end
                    end else begin
                        if (gap_cnt <= 8'd1) valid <= 1'b1;
                        gap_cnt <= gap_cnt - 8'd1;
                    end
                end

                T_DRAIN: begin
                    if (in_ready && !sym_valid) quiet <= quiet + 2'd1;
                    else                        quiet <= 2'd0;
                end

                default: st <= T_IDLE;
            endcase

            if (end_run && !fc_trigger) begin
                st <= T_IDLE; valid <= 1'b0; done <= 1'b1;
                f_stop <= stop_hit; f_wdog <= wdog_hit && !stop_hit;
                if (fall) begin
                    tx_on <= 1'b0; post_cnt <= 3'd4; f_chain <= cfg_chain;
                end
            end
        end
    end

    // ---------------------------------------------------------------- capture RAM
    // 512 x 32, eight symbols to a word; the partial word is rewritten on every
    // symbol, so nothing has to be flushed at the end.
    always @(posedge clk) if (cap_we) cap_mem[cap_n[11:3]] <= cap_acc_n;
    always @(posedge clk) cap_rd_q <= cap_mem[cap_rd_word];

    // ---------------------------------------------------------------- readback
    always @(*) begin
        case (rd_addr)
            12'h024: rd_data = cfg;
            12'h028: rd_data = {23'd0, len};
            12'h02C: rd_data = {2'd0, idx, cap_n, 1'b0, f_chain, f_stop, f_wdog, f_ovf,
                                tx_on, done, (st != T_IDLE)};
            12'h030: rd_data = {8'd0, delay_r};
            12'h034: rd_data = {8'd0, stop_r};
            12'h038: rd_data = post;
            default: rd_data = 32'd0;
        endcase
    end

endmodule

`default_nettype wire
