`timescale 1ns/1ps
// Sequential fixed-point math shared by the geometry and ray units. One result bit (or
// CORDIC step) per clock; pulse start for one cycle, done pulses when the result is ready
// and the result holds until the next start.

// floor(sqrt(x)) for an unsigned 2*N-bit x
module bwgf_seq_sqrt #(
    parameter int N = 36
) (
    input  logic           clk,
    input  logic           rst_n,
    input  logic           start,
    input  logic [2*N-1:0] x,
    output logic           done,
    output logic [N-1:0]   root
);
    localparam int CW = $clog2(N + 1);
    logic [2*N-1:0] v;
    logic [N+1:0]   r;
    logic [CW-1:0]  n;
    logic           busy;
    wire [N+1:0]    r_sh = {r[N-1:0], v[2*N-1 -: 2]};
    wire [N+1:0]    t    = {root, 2'b01};
    wire            ge   = (r_sh >= t);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin busy <= 0; done <= 0; v <= 0; r <= 0; n <= 0; root <= 0; end
        else begin
            done <= 1'b0;
            if (start) begin v <= x; r <= '0; root <= '0; n <= CW'(N); busy <= 1'b1; end
            else if (busy) begin
                r <= ge ? (r_sh - t) : r_sh; root <= {root[N-2:0], ge}; v <= v << 2; n <= n - 1'b1;
                if (n == CW'(1)) begin busy <= 1'b0; done <= 1'b1; end
            end
        end
    end
endmodule
