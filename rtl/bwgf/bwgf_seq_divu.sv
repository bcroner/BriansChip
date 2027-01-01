`timescale 1ns/1ps
// Unsigned num / den where the quotient is known to fit in QW bits (num < den << QW): one
// quotient bit per clock, QW clocks after start. den == 0 gives all ones.
module bwgf_seq_divu #(
    parameter int NW = 96,
    parameter int QW = 32
) (
    input  logic          clk,
    input  logic          rst_n,
    input  logic          start,
    input  logic [NW-1:0] num,
    input  logic [NW-1:0] den,
    output logic [QW-1:0] quot
);
    localparam int CW = $clog2(QW + 1);
    logic [NW:0]   r;
    logic [NW-1:0] d;
    logic [CW-1:0] n;
    wire [NW:0]    r_sh = {r[NW-1:0], quot[QW-1]};
    wire           ge   = (r_sh >= {1'b0, d});
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin r <= '0; d <= '0; n <= '0; quot <= '0; end
        else if (start) begin
            r <= {{(QW+1){1'b0}}, num[NW-1:QW]}; quot <= num[QW-1:0]; d <= den; n <= CW'(QW);   // the low bits of num shift out as quotient bits shift in
        end else if (n != '0) begin
            r <= ge ? (r_sh - {1'b0, d}) : r_sh; quot <= {quot[QW-2:0], ge}; n <= n - 1'b1;
        end
    end
endmodule
