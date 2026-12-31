`timescale 1ns/1ps
// Sequential fixed-point math shared by the geometry and ray units. One result bit (or
// CORDIC step) per clock; pulse start for one cycle, done pulses when the result is ready
// and the result holds until the next start.

// Signed division num / den, truncating toward zero. den == 0 gives 0.
module bwgf_seq_div #(
    parameter int W = 64
) (
    input  logic                clk,
    input  logic                rst_n,
    input  logic                start,
    input  logic signed [W-1:0] num,
    input  logic signed [W-1:0] den,
    output logic                done,
    output logic signed [W-1:0] quot
);
    localparam int CW = $clog2(W + 1);
    logic [W-1:0]  q, d;
    logic [W:0]    r;
    logic [CW-1:0] n;
    logic          neg, busy, zero;
    wire [W:0]     r_sh = {r[W-1:0], q[W-1]};
    wire           ge   = (r_sh >= {1'b0, d});

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin busy <= 0; done <= 0; q <= 0; d <= 0; r <= 0; n <= 0; neg <= 0; zero <= 0; end
        else begin
            done <= 1'b0;
            if (start) begin
                q <= num[W-1] ? -num : num; d <= den[W-1] ? -den : den; r <= '0; n <= CW'(W);
                neg <= num[W-1] ^ den[W-1]; zero <= (den == '0); busy <= 1'b1;
            end else if (busy) begin
                r <= ge ? (r_sh - {1'b0, d}) : r_sh; q <= {q[W-2:0], ge}; n <= n - 1'b1;
                if (n == CW'(1)) begin busy <= 1'b0; done <= 1'b1; end
            end
        end
    end
    assign quot = zero ? '0 : (neg ? -$signed(q) : $signed(q));
endmodule
