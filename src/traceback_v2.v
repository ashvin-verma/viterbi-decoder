`default_nettype none

// Traceback burst over D survivor rows, newest first. The decision read at
// (time, state) is the oldest bit of the predecessor state, so the last read
// (row start_time-(D-1)) is itself the decoded bit: the input bit D-1+M
// symbols before start_time. Following it further would only shift it through
// the state register, which is why the core stores M rows fewer than its
// decision depth.
module traceback_v2 #(
    parameter int K = 5,
    parameter int M = K - 1,
    parameter int D = 24      // rows read per burst
)(
    input  wire clk,
    input  wire rst,

    // Single-cycle start for one traceback burst
    input  wire start,
    input  wire [((D>1)?$clog2(D):1)-1:0] start_time,   // newest row (t); must hold for the whole burst
    input  wire [M-1:0]                   start_state,  // end state at time t (or 0 if forced)
    input  wire                           force_state0,

    // Survivor read interface
    output reg  [((D>1)?$clog2(D):1)-1:0] tb_time,      // drives survivor_mem.rd_time
    output reg  [M-1:0]                   tb_state,     // drives survivor_mem.rd_state
    input  wire                           tb_surv_bit,  // survivor_mem.surv_bit

    // Status + decoded bit (1 pulse per burst)
    output reg                            busy,
    output reg                            dec_bit_valid,
    output reg                            dec_bit
);

    localparam int TIME_W  = (D>1)?$clog2(D):1;

    // busy is the only state. It is one flop, so it has no value to get lost
    // in: an upset starts a burst that then ends like any other, or drops one.

    // Prev time index (wrap)
    wire [TIME_W-1:0] time_prev =
        (tb_time == {TIME_W{1'b0}}) ? TIME_W'(D>0?D-1:0) : (tb_time - TIME_W'(1));

    // The rows are a ring, so the oldest row is the one just after the newest:
    // the burst has read all D rows when the next step back would land on
    // start_time again. No step counter needed. From any tb_time the walk
    // gets there within 2^TIME_W + D steps, provided start_time names a row
    // (the core's row pointer does, see survivor_latch).
    wire oldest_row = (time_prev == start_time);

    // State predecessor given bit (shift-in at MSB)
    function automatic [M-1:0] pred_state(input [M-1:0] s, input bit b);
        pred_state = {b, s[M-1:1]};
    endfunction

    always_ff @(posedge clk or posedge rst) begin
        if (rst) begin
            busy          <= 1'b0;
            tb_time       <= '0;
            tb_state      <= '0;
            dec_bit_valid <= 1'b0;
            dec_bit       <= 1'b0;
        end else begin
            // default outputs
            dec_bit_valid <= 1'b0;

            if (!busy) begin
                if (start) begin
                    busy     <= 1'b1;
                    tb_time  <= start_time;
                    tb_state <= force_state0 ? '0 : start_state;
                end
            end else begin
                // Step one row back using the combinational survivor read:
                // tb_surv_bit is the decision at (tb_time, tb_state). In the
                // first cycle of a burst that is the newest row, and
                // oldest_row is false there (D >= 2).
                tb_state <= pred_state(tb_state, tb_surv_bit);
                tb_time  <= time_prev;

                if (oldest_row) begin
                    dec_bit       <= tb_surv_bit;   // decision at the oldest row
                    dec_bit_valid <= 1'b1;
                    busy          <= 1'b0;
                end
            end
        end
    end

endmodule

`default_nettype wire
