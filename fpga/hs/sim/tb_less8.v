// hsv_less8 (rtl/hsv_acs.v) as synthesis sees it, built from the Xilinx models of
// LUT6_2 and CARRY4, against the subtraction it stands for: all 65536 operands.
`timescale 1ns/1ps
module tb_less8;
    reg  [7:0] a, b;
    wire       y;
    hsv_less8 dut (.a(a), .b(b), .less(y));
    wire [7:0] diff = b - a;
    integer i, bad = 0;
    initial begin
        for (i = 0; i < 65536; i = i + 1) begin
            {b, a} = i[15:0];
            #1 if (y !== diff[7]) bad = bad + 1;
        end
        $display("RESULT less8: 65536 operand pairs, %0d wrong -> %s", bad, bad ? "FAIL" : "PASS");
        $finish;
    end
endmodule
