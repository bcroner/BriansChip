`timescale 1ns/1ps
// Sequential fixed-point math shared by the geometry and ray units. One result bit (or
// CORDIC step) per clock; pulse start for one cycle, done pulses when the result is ready
// and the result holds until the next start.

// atan2(y, x) for y >= 0, as Q4.28 radians in [0, pi]. CORDIC in vectoring mode.
module bwgf_seq_atan2 #(
    parameter int W = 38
) (
    input  logic                clk,
    input  logic                rst_n,
    input  logic                start,
    input  logic        [W-1:0] y,
    input  logic signed [W-1:0] x,
    output logic                done,
    output logic        [31:0]  angle_q28
);
    localparam logic [31:0] PI_Q28 = 32'd843314857;
    logic signed [W+1:0] cx, cy;       // two guard bits: CORDIC gain is 1.65
    logic signed [31:0]  z;
    logic [4:0]          i;
    logic                left, busy, norm;

    function automatic logic [31:0] atan_q28(input logic [4:0] k);
        case (k)
            5'd0: return 32'd210828714;
            5'd1: return 32'd124459457;
            5'd2: return 32'd65760959;
            5'd3: return 32'd33381290;
            5'd4: return 32'd16755422;
            5'd5: return 32'd8385879;
            5'd6: return 32'd4193963;
            5'd7: return 32'd2097109;
            5'd8: return 32'd1048571;
            5'd9: return 32'd524287;
            5'd10: return 32'd262144;
            5'd11: return 32'd131072;
            5'd12: return 32'd65536;
            5'd13: return 32'd32768;
            5'd14: return 32'd16384;
            5'd15: return 32'd8192;
            5'd16: return 32'd4096;
            5'd17: return 32'd2048;
            5'd18: return 32'd1024;
            5'd19: return 32'd512;
            5'd20: return 32'd256;
            5'd21: return 32'd128;
            5'd22: return 32'd64;
            5'd23: return 32'd32;
            5'd24: return 32'd16;
            5'd25: return 32'd8;
            5'd26: return 32'd4;
            5'd27: return 32'd2;
            default: return 32'd0;
        endcase
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin busy <= 0; done <= 0; norm <= 0; cx <= 0; cy <= 0; z <= 0; i <= 0; left <= 0; angle_q28 <= 0; end
        else begin
            done <= 1'b0;
            if (start) begin
                left <= x[W-1]; cx <= x[W-1] ? -(W+2)'(x) : (W+2)'(x); cy <= $signed({2'b00, y});
                z <= '0; i <= '0; norm <= 1'b1; busy <= 1'b1;
            end else if (busy && norm) begin
                // Scale small operands up so the angle keeps full precision
                if ((cx == '0 && cy == '0) || cx[W-1] || cy[W-1] || cx[W-2] || cy[W-2]) norm <= 1'b0;
                else begin cx <= cx <<< 1; cy <= cy <<< 1; end
            end else if (busy) begin
                if (cy[W+1]) begin cx <= cx - (cy >>> i); cy <= cy + (cx >>> i); z <= z - $signed(atan_q28(i)); end
                else         begin cx <= cx + (cy >>> i); cy <= cy - (cx >>> i); z <= z + $signed(atan_q28(i)); end
                i <= i + 5'd1;
                if (i == 5'd27) begin norm <= 1'b1; busy <= 1'b0; end
            end else if (norm && i == 5'd28) begin
                angle_q28 <= left ? (PI_Q28 - 32'(z)) : 32'(z); i <= '0; done <= 1'b1;
            end
        end
    end
endmodule
