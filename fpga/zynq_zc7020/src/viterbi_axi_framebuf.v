// =============================================================================
// viterbi_axi_framebuf.v -- AXI-Lite frame buffer for Viterbi decoder
//
// Replaces the byte-at-a-time GPIO bridge with a BRAM-backed AXI-Lite
// peripheral. The host writes an entire encoded frame into INPUT_BUF,
// sets FRAME_LEN, triggers CTRL, and reads decoded output from OUTPUT_BUF.
//
// Register Map (4 KB window):
//   0x000  CTRL       R/W  [0]=trigger (auto-clear), [1]=soft_reset
//                          [2]=with the trigger: no rst_n pulse, the decoder
//                              carries on from the state it is in
//                          [3]=start a transmit run (see fb_tx_engine.v)
//   0x004  STATUS     RO   [0]=busy, [1]=done, [15:8]=output byte count
//                          [2]=the decode was cut short by transmit mode
//   0x008  FRAME_LEN  R/W  [8:0]=input byte count (1-256)
//   0x018  FEATURES   RO   [0]=transmit engine, [1]=trellis capture taps,
//                          [7:4]=path-metric bits of the TT decoder,
//                          [15:8]=BER lanes, [19:16]=path-metric bits of the
//                          BER lanes, [20]=BER lanes share a metric bank with
//                          the transmitter's parity (as the K=7 chip does),
//                          [31:24]=build variant (0 = web demo, 1 = chip)
//   0x01C  SRC_ID     RO   first 32 bits of the git tree id of src/ at build
//   0x020-0x038            transmit engine registers (fb_tx_engine.v)
//   0x040  RX_CFG     R/W  [0]=force_state0 (ui_in[3]) during decodes
//                          [1]=decodes started without rst_n offer their first
//                              byte with byte_valid held high from the start,
//                              instead of a pulse once byte_in_ready is seen
//   0x044  RX_SPLIT   RO   [8:0]=output bytes captured when ui_in[6] last rose
//   0x048  PINS       RO   {uio_in, ui_in, uio_out, uo_out} right now
//   0x400  INPUT_BUF  WO   256-byte input buffer (64 x 32-bit words)
//   0x500  TX_BUF     WO   256-byte transmit buffer (fb_tx_engine.v)
//   0x800  OUTPUT_BUF RO   256-byte output buffer (64 x 32-bit words)
//   0x1000 TX_CAP     RO   captured transmitter symbols (fb_tx_engine.v)
// Addresses not listed read 0xDEADBEEF, as every address from 0x018 up to
// 0x0FF did before the transmit engine existed.
//
// Frame Controller FSM:
//   FC_IDLE -> FC_RESET -> FC_FEED -> FC_DRAIN -> FC_DONE -> FC_IDLE
// (FC_RESET is skipped with CTRL[2] and for a decode chained to a transmit
// run. A transmit run takes the pins away from a decode in progress.)
// =============================================================================

`default_nettype none

module viterbi_axi_framebuf #(
    parameter [31:0] HW_CONFIG = 32'h0,
    parameter [31:0] FEATURES  = 32'h0,   // bit 0 is set here
    parameter [31:0] SRC_ID    = 32'h0
) (
    // AXI-Lite slave interface
    input  wire        S_AXI_ACLK,
    input  wire        S_AXI_ARESETN,

    input  wire [17:0] S_AXI_AWADDR,
    input  wire [2:0]  S_AXI_AWPROT,
    input  wire        S_AXI_AWVALID,
    output reg         S_AXI_AWREADY,

    input  wire [31:0] S_AXI_WDATA,
    input  wire [3:0]  S_AXI_WSTRB,
    input  wire        S_AXI_WVALID,
    output reg         S_AXI_WREADY,

    output reg  [1:0]  S_AXI_BRESP,
    output reg         S_AXI_BVALID,
    input  wire        S_AXI_BREADY,

    input  wire [17:0] S_AXI_ARADDR,
    input  wire [2:0]  S_AXI_ARPROT,
    input  wire        S_AXI_ARVALID,
    output reg         S_AXI_ARREADY,

    output reg  [31:0] S_AXI_RDATA,
    output reg  [1:0]  S_AXI_RRESP,
    output reg         S_AXI_RVALID,
    input  wire        S_AXI_RREADY,

    // TT module interface
    output wire [7:0]  tt_ui_in,
    output wire [7:0]  tt_uio_in,
    input  wire [7:0]  tt_uo_out,
    input  wire [7:0]  tt_uio_out,

    // Reset to TT module (active-low)
    output wire        tt_rst_n,

    // Trellis capture taps from the decoder core
    input  wire        dbg_sweep,
    input  wire [7:0]  dbg_idx,
    input  wire [7:0]  dbg_pm,
    input  wire        dbg_surv,
    input  wire        dbg_commit,
    input  wire [7:0]  dbg_best,

    // BER tester register bus (0x100-0x17F)
    output wire        ber_wr_en,
    output wire [4:0]  ber_wr_addr,
    output wire [31:0] ber_wr_data,
    output wire [4:0]  ber_rd_addr,
    input  wire [31:0] ber_rd_data,

    // Status LEDs
    output wire        led_mode,
    output wire        led_busy,
    output wire        led_done
);

    // =========================================================================
    // Address decode constants
    // =========================================================================
    localparam ADDR_CTRL      = 12'h000;
    localparam ADDR_STATUS    = 12'h004;
    localparam ADDR_FRAME_LEN = 12'h008;
    localparam ADDR_IN_BASE   = 12'h400;
    localparam ADDR_IN_END    = 12'h4FC;  // 64 words = 256 bytes
    localparam ADDR_OUT_BASE  = 12'h800;
    localparam ADDR_OUT_END   = 12'h8FC;
    localparam ADDR_CAP_ENTRIES = 12'h00C;   // RO [16:0] ACS entries captured, [17] full
    localparam ADDR_CAP_STEPS   = 12'h010;   // RO [10:0] trellis steps (commits) captured
    localparam ADDR_HW_CONFIG   = 12'h014;   // RO {ver[1:0], G1[8:0], G0[8:0], D[7:0], K[3:0]}
    localparam ADDR_FEATURES    = 12'h018;
    localparam ADDR_SRC_ID      = 12'h01C;
    localparam ADDR_TX_CTRL     = 12'h020;   // 0x020-0x03C: fb_tx_engine
    localparam ADDR_RX_CFG      = 12'h040;
    localparam ADDR_RX_SPLIT    = 12'h044;
    localparam ADDR_PINS        = 12'h048;
    // 0x500-0x5FC     : transmit buffer (fb_tx_engine)
    // 0x1000-0x17FC   : captured transmitter symbols (fb_tx_engine)
    // 0x100-0x17F     : BER tester registers
    // 0x10000-0x13FFF : survivor bits, entry e -> word e/32, bit e%32
    // 0x14000-0x140FF : best state per step, step t -> word t/4, byte t%4
    // 0x20000-0x3FFFF : path metrics, entry e -> word e/4, byte e%4
    //   entry e = t * 2^(K-1) + state   (ACS results in sweep order)

    // =========================================================================
    // Internal registers
    // =========================================================================
    reg        ctrl_trigger;      // [0] auto-clears after FSM starts
    reg        ctrl_soft_reset;   // [1] manual soft reset
    reg        ctrl_no_rst;       // [2] the trigger skips the rst_n pulse
    reg        tx_start_r;        // CTRL[3] or TX_CTRL[0], one clock
    reg        tx_abort_r;        // TX_CTRL[1], one clock
    reg        rx_force0;         // RX_CFG[0]
    reg        rx_early;          // RX_CFG[1]
    reg        fc_aborted;        // STATUS[2]
    reg [8:0]  rx_split;
    reg [8:0]  frame_len;         // input byte count (1-256, 0 = 256)
    reg        status_busy;
    reg        status_done;
    reg [7:0]  out_byte_count;

    // =========================================================================
    // Input BRAM (256 x 8, written as 32-bit words from AXI)
    // =========================================================================
    reg [7:0] input_bram [0:255];
    reg [7:0] output_bram [0:255];

    // Trellis capture memories (see capture section below)
    reg [31:0] cap_pm_mem   [0:32767];
    reg [31:0] cap_surv_mem [0:4095];
    reg [31:0] cap_best_mem [0:255];
    reg [16:0] cap_e;
    reg        cap_full;
    reg [10:0] cap_steps;
    reg [31:0] cap_pm_acc, cap_surv_acc, cap_best_acc;
    reg [31:0] cap_pm_q, cap_surv_q, cap_best_q;

    // =========================================================================
    // Frame Controller FSM
    // =========================================================================
    localparam [2:0]
        FC_IDLE  = 3'd0,
        FC_RESET = 3'd1,
        FC_FEED  = 3'd2,
        FC_DRAIN = 3'd3,
        FC_DONE  = 3'd4;

    reg [2:0]  fc_state;
    reg [8:0]  fc_rd_idx;       // input read index (byte address)
    reg [8:0]  fc_wr_idx;       // output write index
    reg [3:0]  fc_rst_cnt;      // reset hold counter
    reg [13:0] fc_timeout;      // drain timeout counter (fallback)
    reg [6:0]  fc_quiet;        // cycles the decoder has been fully idle in DRAIN
    reg [8:0]  fc_frame_len_r;  // latched frame length

    // TT module control signals from FSM
    reg        fc_byte_valid;   // pulse byte_valid to TT
    reg        fc_mode;         // mode bit
    reg        fc_rst_active;   // active during reset phase
    reg        fc_wait_ack;     // delay rd_idx increment after byte_valid pulse
    reg        fc_hold_first;   // first byte offered with byte_valid held (RX_CFG[1])

    // =========================================================================
    // Auto-ack: detect rising edge of byte_out_valid from TT
    // =========================================================================
    // Transmit engine (declared here, instantiated below)
    wire       tx_pin, tx_drive_uio, tx_preempt, tx_rise, tx_chain;
    wire [5:0] tx_ui;
    wire [7:0] tx_uio;
    wire [31:0] tx_rd_data, tx_cap_q;

    // In transmit mode uo_out[1] is the transmitter's symbol valid
    wire packer_valid = tt_uo_out[1] & ~tx_pin;  // byte_out_valid
    reg  pv_prev;

    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN)
            pv_prev <= 1'b0;
        else
            pv_prev <= packer_valid;
    end

    wire auto_ack_pulse = packer_valid & ~pv_prev;

    // =========================================================================
    // TT module input wiring
    // =========================================================================
    // ui_in: [7]=mode, [6]=transmit, [5]=unused, [4]=read_ack, [3]=force_state0,
    //        [2:1]=sym, [0]=byte_valid. In transmit mode [5:0] belong to the
    //        transmit engine.
    assign tt_ui_in = tx_pin ? {fc_mode, 1'b1, tx_ui} : {
        fc_mode,              // [7] mode
        2'b0,                 // [6:5] transmit off, read_en unused (uio_out is seen directly)
        auto_ack_pulse,       // [4] read_ack (auto-ack packer)
        rx_force0,            // [3] force_state0
        2'b0,                 // [2:1] sym (unused in mode 1)
        fc_byte_valid         // [0] byte_valid
    };

    // data byte from BRAM; the rate code and transmit bytes from the engine
    assign tt_uio_in = tx_drive_uio ? tx_uio : input_bram[fc_rd_idx[7:0]];

    // TT reset: active low, asserted during FC_RESET phase or manual soft reset
    assign tt_rst_n = S_AXI_ARESETN & ~fc_rst_active & ~ctrl_soft_reset;

    // =========================================================================
    // Frame Controller FSM
    // =========================================================================
    wire byte_in_ready = tt_uo_out[0];  // unpacker ready for next byte
    // Decoder quiet: unpacker empty, core ready, no packer byte in flight.
    // rx_sym_ready does not wait for the traceback of the last symbol (its
    // bit follows up to D-M cycles later): the quiet count in FC_DRAIN is
    // longer than that.
    wire dec_quiet = byte_in_ready && tt_uo_out[2] && !packer_valid && !auto_ack_pulse;

    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN || ctrl_soft_reset) begin
            fc_state       <= FC_IDLE;
            fc_rd_idx      <= 9'd0;
            fc_rst_cnt     <= 4'd0;
            fc_timeout     <= 14'd0;
            fc_quiet       <= 7'd0;
            fc_byte_valid  <= 1'b0;
            fc_mode        <= 1'b0;
            fc_rst_active  <= 1'b0;
            fc_wait_ack    <= 1'b0;
            fc_hold_first  <= 1'b0;
            fc_aborted     <= 1'b0;
            status_busy    <= 1'b0;
            status_done    <= 1'b0;
            out_byte_count <= 8'd0;
            fc_frame_len_r <= 9'd0;
        end else begin
            // Default: clear single-cycle pulse
            fc_byte_valid <= 1'b0;

            case (fc_state)
                FC_IDLE: begin
                    if (ctrl_trigger) begin
                        fc_frame_len_r <= (frame_len == 9'd0) ? 9'd256 : frame_len;
                        fc_rd_idx      <= 9'd0;
                        fc_wait_ack    <= 1'b0;
                        fc_aborted     <= 1'b0;
                        status_busy    <= 1'b1;
                        status_done    <= 1'b0;
                        out_byte_count <= 8'd0;
                        if (ctrl_no_rst) begin
                            // no rst_n pulse: straight to Mode 1 and feeding
                            fc_state      <= FC_FEED;
                            fc_mode       <= 1'b1;
                            fc_byte_valid <= rx_early;
                            fc_hold_first <= rx_early;
                        end else begin
                            fc_state      <= FC_RESET;
                            fc_rst_cnt    <= 4'd8;  // 8-cycle reset pulse
                            fc_mode       <= 1'b0;  // mode=0 before transition
                            fc_rst_active <= 1'b1;
                            fc_hold_first <= 1'b0;
                        end
                    end
                end

                FC_RESET: begin
                    if (fc_rst_cnt == 4'd0) begin
                        // End reset, set mode=1 (triggers soft reset via mode transition)
                        fc_rst_active <= 1'b0;
                        fc_mode       <= 1'b1;
                        fc_state      <= FC_FEED;
                    end else begin
                        fc_rst_cnt <= fc_rst_cnt - 4'd1;
                    end
                end

                FC_FEED: begin
                    // First byte with byte_valid held (RX_CFG[1]): the chip takes
                    // it on the first edge it is ready, which after transmit mode
                    // is the first edge its receive path is out of reset.
                    if (fc_hold_first) begin
                        if (byte_in_ready) begin
                            fc_hold_first <= 1'b0;
                            fc_rd_idx     <= fc_rd_idx + 9'd1;
                        end else
                            fc_byte_valid <= 1'b1;
                    end
                    // After a byte_valid pulse, advance rd_idx on the NEXT cycle
                    // (so data is stable on tt_uio_in while byte_valid is high)
                    else if (fc_wait_ack) begin
                        fc_rd_idx   <= fc_rd_idx + 9'd1;
                        fc_wait_ack <= 1'b0;
                    end else if (fc_rd_idx >= fc_frame_len_r) begin
                        // All input bytes sent, wait for output
                        fc_state   <= FC_DRAIN;
                        fc_timeout <= 14'd0;
                        fc_quiet   <= 7'd0;
                    end else if (byte_in_ready && !fc_byte_valid) begin
                        // Pulse byte_valid — data at bram[fc_rd_idx] is on bus
                        fc_byte_valid <= 1'b1;
                        fc_wait_ack   <= 1'b1;
                    end
                end

                FC_DRAIN: begin
                    // Done once the decoder has been idle for 127 cycles (longer
                    // than any gap between a commit and its traceback output,
                    // D+4 <= 64 cycles at K=9), or on the 8191-cycle fallback.
                    // Previously this always waited the full 8191 cycles
                    // (164 us at 50 MHz), most of the per-frame time at K=3.
                    fc_timeout <= fc_timeout + 14'd1;
                    fc_quiet   <= dec_quiet ? fc_quiet + 7'd1 : 7'd0;
                    if (fc_quiet == 7'd127 || fc_timeout >= 14'd8191) begin
                        fc_state <= FC_DONE;
                    end
                end

                FC_DONE: begin
                    status_busy    <= 1'b0;
                    status_done    <= 1'b1;
                    out_byte_count <= fc_wr_idx[7:0];
                    fc_state       <= FC_IDLE;
                end

                default: fc_state <= FC_IDLE;
            endcase

            // A transmit run takes the pins: whatever decode is in progress
            // ends here, with the bytes it has produced so far (RX_SPLIT has
            // the exact count once ui_in[6] is high).
            if (tx_preempt) begin
                fc_state      <= FC_IDLE;
                fc_byte_valid <= 1'b0;
                fc_rst_active <= 1'b0;
                fc_wait_ack   <= 1'b0;
                fc_hold_first <= 1'b0;
                if (fc_state != FC_IDLE) begin
                    status_busy    <= 1'b0;
                    status_done    <= 1'b1;
                    fc_aborted     <= 1'b1;
                    out_byte_count <= fc_wr_idx[7:0];
                end
            end

            // Decode chained to a transmit run: ui_in[6] falls on this edge and
            // the frame in INPUT_BUF is fed with no rst_n pulse. Its output is
            // appended to what the output buffer holds.
            if (tx_chain) begin
                fc_state       <= FC_FEED;
                fc_frame_len_r <= (frame_len == 9'd0) ? 9'd256 : frame_len;
                fc_rd_idx      <= 9'd0;
                fc_mode        <= 1'b1;
                fc_rst_active  <= 1'b0;
                fc_wait_ack    <= 1'b0;
                fc_byte_valid  <= rx_early;
                fc_hold_first  <= rx_early;
                fc_aborted     <= 1'b0;
                status_busy    <= 1'b1;
                status_done    <= 1'b0;
            end
        end
    end

    // =========================================================================
    // Output capture: write decoded bytes to output BRAM
    // Resets on trigger (via fc_wr_idx_rst flag from register write block)
    // =========================================================================
    reg fc_wr_idx_rst;
    wire out_cap = auto_ack_pulse && (fc_wr_idx < 9'd256);

    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN || fc_wr_idx_rst || ctrl_soft_reset) begin
            fc_wr_idx <= 9'd0;
        end else if (out_cap) begin
            output_bram[fc_wr_idx[7:0]] <= tt_uio_out;
            fc_wr_idx <= fc_wr_idx + 9'd1;
        end
    end

    // Output bytes in the buffer when transmit mode took over (a byte captured
    // on the same edge counts)
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN)
            rx_split <= 9'd0;
        else if (tx_rise)
            rx_split <= fc_wr_idx + {8'd0, out_cap};
    end

    // =========================================================================
    // AXI-Lite Write Channel
    // =========================================================================
    reg [17:0] aw_addr_r;
    reg        aw_done;
    reg        w_done;

    // Write address handshake
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            S_AXI_AWREADY <= 1'b0;
            aw_addr_r     <= 18'd0;
            aw_done       <= 1'b0;
        end else begin
            if (S_AXI_AWVALID && !aw_done) begin
                S_AXI_AWREADY <= 1'b1;
                aw_addr_r     <= S_AXI_AWADDR;
                aw_done       <= 1'b1;
            end else begin
                S_AXI_AWREADY <= 1'b0;
            end
            if (S_AXI_BVALID && S_AXI_BREADY)
                aw_done <= 1'b0;
        end
    end

    // Write data handshake
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            S_AXI_WREADY <= 1'b0;
            w_done       <= 1'b0;
        end else begin
            if (S_AXI_WVALID && !w_done) begin
                S_AXI_WREADY <= 1'b1;
                w_done       <= 1'b1;
            end else begin
                S_AXI_WREADY <= 1'b0;
            end
            if (S_AXI_BVALID && S_AXI_BREADY)
                w_done <= 1'b0;
        end
    end

    // Write response
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            S_AXI_BVALID <= 1'b0;
            S_AXI_BRESP  <= 2'b00;
        end else begin
            if (aw_done && w_done && !S_AXI_BVALID) begin
                S_AXI_BVALID <= 1'b1;
                S_AXI_BRESP  <= 2'b00;  // OKAY
            end else if (S_AXI_BVALID && S_AXI_BREADY) begin
                S_AXI_BVALID <= 1'b0;
            end
        end
    end

    // Register writes
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            ctrl_trigger    <= 1'b0;
            ctrl_soft_reset <= 1'b0;
            ctrl_no_rst     <= 1'b0;
            tx_start_r      <= 1'b0;
            tx_abort_r      <= 1'b0;
            rx_force0       <= 1'b0;
            rx_early        <= 1'b0;
            frame_len       <= 9'd0;
            fc_wr_idx_rst   <= 1'b0;
        end else begin
            // Auto-clear trigger after one cycle
            if (ctrl_trigger)
                ctrl_trigger <= 1'b0;

            fc_wr_idx_rst <= 1'b0;
            tx_start_r    <= 1'b0;
            tx_abort_r    <= 1'b0;

            // Process write when both address and data are ready
            if (aw_done && w_done && !S_AXI_BVALID) begin
                if (aw_addr_r[17:12] != 6'd0) begin
                    // capture regions are read-only
                end
                else if (aw_addr_r[11:0] == ADDR_CTRL) begin
                    if (S_AXI_WSTRB[0]) begin
                        ctrl_trigger    <= S_AXI_WDATA[0];
                        ctrl_soft_reset <= S_AXI_WDATA[1];
                        ctrl_no_rst     <= S_AXI_WDATA[2];
                        tx_start_r      <= S_AXI_WDATA[3];
                        if (S_AXI_WDATA[0])
                            fc_wr_idx_rst <= 1'b1;  // reset output index on trigger
                    end
                end
                else if (aw_addr_r[11:0] == ADDR_TX_CTRL) begin
                    if (S_AXI_WSTRB[0]) begin
                        tx_start_r <= S_AXI_WDATA[0];
                        tx_abort_r <= S_AXI_WDATA[1];
                        // A run started on its own, with no decode in progress:
                        // a decode chained to it writes its output from 0.
                        if (S_AXI_WDATA[0] && fc_state == FC_IDLE)
                            fc_wr_idx_rst <= 1'b1;
                    end
                end
                else if (aw_addr_r[11:0] == ADDR_RX_CFG) begin
                    if (S_AXI_WSTRB[0]) begin
                        rx_force0 <= S_AXI_WDATA[0];
                        rx_early  <= S_AXI_WDATA[1];
                    end
                end
                else if (aw_addr_r[11:0] == ADDR_FRAME_LEN) begin
                    if (S_AXI_WSTRB[0])
                        frame_len[7:0] <= S_AXI_WDATA[7:0];
                    if (S_AXI_WSTRB[1])
                        frame_len[8]   <= S_AXI_WDATA[8];
                end
                else if (aw_addr_r[11:0] >= ADDR_IN_BASE && aw_addr_r[11:0] <= ADDR_IN_END) begin
                    // Write to input BRAM (4 bytes per 32-bit word)
                    // Word address: (addr - 0x400) / 4 -> byte base = word_idx * 4
                    // Each 32-bit write stores up to 4 bytes
                    if (S_AXI_WSTRB[0])
                        input_bram[{aw_addr_r[7:2], 2'b00}] <= S_AXI_WDATA[7:0];
                    if (S_AXI_WSTRB[1])
                        input_bram[{aw_addr_r[7:2], 2'b01}] <= S_AXI_WDATA[15:8];
                    if (S_AXI_WSTRB[2])
                        input_bram[{aw_addr_r[7:2], 2'b10}] <= S_AXI_WDATA[23:16];
                    if (S_AXI_WSTRB[3])
                        input_bram[{aw_addr_r[7:2], 2'b11}] <= S_AXI_WDATA[31:24];
                end
            end
        end
    end

    // =========================================================================
    // AXI-Lite Read Channel
    // =========================================================================
    reg [17:0] ar_addr_r;

    // Read address handshake
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            S_AXI_ARREADY <= 1'b0;
            ar_addr_r     <= 18'd0;
        end else begin
            if (S_AXI_ARVALID && !S_AXI_ARREADY) begin
                S_AXI_ARREADY <= 1'b1;
                ar_addr_r     <= S_AXI_ARADDR;
            end else begin
                S_AXI_ARREADY <= 1'b0;
            end
        end
    end

    // Read data + response
    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN) begin
            S_AXI_RVALID <= 1'b0;
            S_AXI_RDATA  <= 32'd0;
            S_AXI_RRESP  <= 2'b00;
        end else begin
            if (S_AXI_ARREADY) begin
                S_AXI_RVALID <= 1'b1;
                S_AXI_RRESP  <= 2'b00;  // OKAY

                if (ar_addr_r[17])
                    S_AXI_RDATA <= cap_pm_q;
                else if (ar_addr_r[16] && !ar_addr_r[14])
                    S_AXI_RDATA <= cap_surv_q;
                else if (ar_addr_r[16])
                    S_AXI_RDATA <= cap_best_q;
                else if (ar_addr_r[15:11] == 5'b00010)             // 0x1000-0x17FF
                    S_AXI_RDATA <= tx_cap_q;
                else if (ar_addr_r[15:12] != 4'd0)
                    S_AXI_RDATA <= 32'hDEADBEEF;
                else if (ar_addr_r[11:7] == 5'b00010)          // 0x100-0x17F
                    S_AXI_RDATA <= ber_rd_data;
                else if (ar_addr_r[11:0] == ADDR_CAP_ENTRIES)
                    S_AXI_RDATA <= {14'd0, cap_full, cap_e};
                else if (ar_addr_r[11:0] == ADDR_CAP_STEPS)
                    S_AXI_RDATA <= {21'd0, cap_steps};
                else if (ar_addr_r[11:0] == ADDR_HW_CONFIG)
                    S_AXI_RDATA <= HW_CONFIG;
                else if (ar_addr_r[11:0] == ADDR_FEATURES)
                    S_AXI_RDATA <= FEATURES | 32'd1;
                else if (ar_addr_r[11:0] == ADDR_SRC_ID)
                    S_AXI_RDATA <= SRC_ID;
                else if (ar_addr_r[11:5] == 7'b0000_001)           // 0x020-0x03F
                    S_AXI_RDATA <= tx_rd_data;
                else if (ar_addr_r[11:0] == ADDR_RX_CFG)
                    S_AXI_RDATA <= {30'd0, rx_early, rx_force0};
                else if (ar_addr_r[11:0] == ADDR_RX_SPLIT)
                    S_AXI_RDATA <= {23'd0, rx_split};
                else if (ar_addr_r[11:0] == ADDR_PINS)
                    S_AXI_RDATA <= {tt_uio_in, tt_ui_in, tt_uio_out, tt_uo_out};
                else if (ar_addr_r[11:0] == ADDR_CTRL)
                    S_AXI_RDATA <= {29'd0, ctrl_no_rst, ctrl_soft_reset, ctrl_trigger};
                else if (ar_addr_r[11:0] == ADDR_STATUS)
                    S_AXI_RDATA <= {16'd0, out_byte_count, 5'd0, fc_aborted, status_done, status_busy};
                else if (ar_addr_r[11:0] == ADDR_FRAME_LEN)
                    S_AXI_RDATA <= {23'd0, frame_len};
                else if (ar_addr_r[11:0] >= ADDR_OUT_BASE && ar_addr_r[11:0] <= ADDR_OUT_END) begin
                    // Read from output BRAM (4 bytes per word)
                    S_AXI_RDATA <= {
                        output_bram[{ar_addr_r[7:2], 2'b11}],
                        output_bram[{ar_addr_r[7:2], 2'b10}],
                        output_bram[{ar_addr_r[7:2], 2'b01}],
                        output_bram[{ar_addr_r[7:2], 2'b00}]
                    };
                end
                else
                    S_AXI_RDATA <= 32'hDEADBEEF;  // unmapped
            end else if (S_AXI_RVALID && S_AXI_RREADY) begin
                S_AXI_RVALID <= 1'b0;
            end
        end
    end

    // =========================================================================
    // Transmit engine
    // =========================================================================
    wire        reg_wr = aw_done && w_done && !S_AXI_BVALID && (aw_addr_r[17:12] == 6'd0);

    fb_tx_engine u_tx (
        .clk         (S_AXI_ACLK),
        .resetn      (S_AXI_ARESETN),
        .soft_reset  (ctrl_soft_reset),
        .wr_en       (reg_wr),
        .wr_addr     (aw_addr_r[11:0]),
        .wr_data     (S_AXI_WDATA),
        .wr_strb     (S_AXI_WSTRB),
        .rd_addr     (ar_addr_r[11:0]),
        .rd_data     (tx_rd_data),
        .cap_rd_word (S_AXI_ARADDR[10:2]),
        .cap_rd_q    (tx_cap_q),
        .start       (tx_start_r),
        .abort       (tx_abort_r),
        .fc_trigger  (ctrl_trigger),
        .tt_uo_out   (tt_uo_out),
        .tx_pin      (tx_pin),
        .drive_uio   (tx_drive_uio),
        .tx_ui       (tx_ui),
        .tx_uio      (tx_uio),
        .fc_preempt  (tx_preempt),
        .tx_rise     (tx_rise),
        .chain_start (tx_chain)
    );

    // =========================================================================
    // BER tester register bus
    // =========================================================================
    assign ber_wr_en   = aw_done && w_done && !S_AXI_BVALID &&
                         (aw_addr_r[17:12] == 6'd0) && (aw_addr_r[11:7] == 5'b00010);
    assign ber_wr_addr = aw_addr_r[6:2];
    assign ber_wr_data = S_AXI_WDATA;
    assign ber_rd_addr = ar_addr_r[6:2];

    // =========================================================================
    // Trellis capture (block RAM). Records every ACS result of the frame
    // being decoded: path metric + survivor bit per (step, state), and the
    // best state chosen at each commit. Cleared on frame trigger.
    // =========================================================================
    wire [31:0] pm_acc_n  = (cap_e[1:0] == 2'd0) ? {24'd0, dbg_pm}
                           : (cap_pm_acc | ({24'd0, dbg_pm} << {cap_e[1:0], 3'b000}));
    wire [31:0] surv_acc_n = (cap_e[4:0] == 5'd0) ? {31'd0, dbg_surv}
                           : (cap_surv_acc | ({31'd0, dbg_surv} << cap_e[4:0]));
    wire [31:0] best_acc_n = (cap_steps[1:0] == 2'd0) ? {24'd0, dbg_best}
                           : (cap_best_acc | ({24'd0, dbg_best} << {cap_steps[1:0], 3'b000}));

    wire cap_we_e    = dbg_sweep && !cap_full && status_busy;
    wire cap_we_step = dbg_commit && (cap_steps < 11'd1024) && status_busy;

    always @(posedge S_AXI_ACLK) begin
        if (!S_AXI_ARESETN || fc_wr_idx_rst) begin
            cap_e <= 17'd0; cap_full <= 1'b0; cap_steps <= 11'd0;
            cap_pm_acc <= 32'd0; cap_surv_acc <= 32'd0; cap_best_acc <= 32'd0;
        end else begin
            if (cap_we_e) begin
                cap_pm_acc   <= pm_acc_n;
                cap_surv_acc <= surv_acc_n;
                cap_e        <= cap_e + 17'd1;
                if (cap_e == 17'h1FFFF) cap_full <= 1'b1;
            end
            if (cap_we_step) begin
                cap_best_acc <= best_acc_n;
                cap_steps    <= cap_steps + 11'd1;
            end
        end
    end

    // BRAM write ports (rewrite the partial word each time -> no flush needed)
    always @(posedge S_AXI_ACLK) if (cap_we_e)    cap_pm_mem[cap_e[16:2]]       <= pm_acc_n;
    always @(posedge S_AXI_ACLK) if (cap_we_e)    cap_surv_mem[cap_e[16:5]]     <= surv_acc_n;
    always @(posedge S_AXI_ACLK) if (cap_we_step) cap_best_mem[cap_steps[9:2]]  <= best_acc_n;

    // BRAM read ports: address sampled from ARADDR during the handshake
    // cycle; data used one cycle later when ARREADY is high.
    always @(posedge S_AXI_ACLK) cap_pm_q   <= cap_pm_mem[S_AXI_ARADDR[16:2]];
    always @(posedge S_AXI_ACLK) cap_surv_q <= cap_surv_mem[S_AXI_ARADDR[13:2]];
    always @(posedge S_AXI_ACLK) cap_best_q <= cap_best_mem[S_AXI_ARADDR[9:2]];

    // =========================================================================
    // LED status outputs
    // =========================================================================
    assign led_mode = fc_mode;
    assign led_busy = status_busy;
    assign led_done = status_done;

endmodule

`default_nettype wire
