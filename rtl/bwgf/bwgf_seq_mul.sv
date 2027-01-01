`timescale 1ns/1ps
// Signed a * b, truncated to PW bits. Two bits of b per clock, and it stops when the rest of b
// is zero, so small factors finish early. Pulse start; p is the product once busy is low.
// a and b are taken one clock after start and must hold until then. That clock lets each multiplier
// keep its own copy of start: one start wire loading every register of 24 multipliers was the
// slowest path of the rasteriser once wires were counted.
module bwgf_seq_mul #(
    parameter int AW = 49,
    parameter int BW = 46,
    parameter int PW = 96
) (
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 start,
    input  logic signed [AW-1:0] a,
    input  logic signed [BW-1:0] b,
    output logic                 busy,
    output logic [PW-1:0]        p
);
    logic [PW-1:0] sh;
    logic [BW-1:0] m;
    logic          neg, load;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin busy <= 1'b0; load <= 1'b0; p <= '0; sh <= '0; m <= '0; neg <= 1'b0; end
        else if (start) begin busy <= 1'b1; load <= 1'b1; end
        else if (load) begin
            sh <= PW'(a); m <= b[BW-1] ? BW'(-b) : BW'(b); neg <= b[BW-1]; p <= '0; load <= 1'b0;
        end else if (busy) begin
            if (m == '0) begin busy <= 1'b0; if (neg) p <= -p; end
            else begin
                p  <= p + (m[0] ? sh : '0) + (m[1] ? {sh[PW-2:0], 1'b0} : '0);
                sh <= {sh[PW-3:0], 2'b00};
                m  <= {2'b00, m[BW-1:2]};
            end
        end
    end
endmodule
