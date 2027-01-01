`timescale 1ns/1ps
// Base-2 logarithm and exponential in Q16.16, one result bit per clock; pulse start for one
// cycle, done pulses when the result is ready and the result holds until the next start.
//   log2: x <= 0 gives -32768. exp2: results past 32767.99 saturate.
module bwgf_seq_log2exp2 (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               start,
    input  logic               is_exp,
    input  logic signed [31:0] x,
    output logic               done,
    output logic signed [31:0] y
);
    logic        busy, exp_r;
    logic [4:0]  n;
    logic [31:0] m;             // log2: mantissa, 1.31. exp2: running product, 2.30
    logic [15:0] frac;          // log2: result bits so far. exp2: exponent bits still to use
    logic signed [15:0] whole;
    logic [31:0] k;             // 2 ** (2 ** -(n + 1)), 2.30

    always_comb begin
        case (n)
            5'd0: k = 32'h5A82799A;
            5'd1: k = 32'h4C1BF829;
            5'd2: k = 32'h45CAE0F2;
            5'd3: k = 32'h42D561B4;
            5'd4: k = 32'h4166C34C;
            5'd5: k = 32'h40B268FA;
            5'd6: k = 32'h4058F6A8;
            5'd7: k = 32'h402C6BE9;
            5'd8: k = 32'h4016321B;
            5'd9: k = 32'h400B1818;
            5'd10: k = 32'h40058BCE;
            5'd11: k = 32'h4002C5D8;
            5'd12: k = 32'h400162E8;
            5'd13: k = 32'h4000B173;
            5'd14: k = 32'h400058B9;
            5'd15: k = 32'h40002C5D;
            default: k = 32'h40000000;
        endcase
    end

    logic [4:0] msb;
    always_comb begin
        msb = 5'd0;
        for (int i = 0; i < 32; i++) if (x[i]) msb = i[4:0];
    end

    wire [63:0] square  = 64'(m) * 64'(m);              // 2.62
    wire [63:0] product = 64'(m) * 64'(k);              // 4.60

    // m holds 1 <= 2**frac < 2 in 2.30; the result needs m * 2**(whole + 16) / 2**30, rounded
    wire signed [15:0] drop = 16'sd14 - whole;
    wire [31:0] scaled = (drop > 16'sd31) ? 32'd0 : (drop <= 16'sd0) ? m : ((m >> (drop[4:0] - 5'd1)) + 32'd1) >> 1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin busy <= 0; done <= 0; exp_r <= 0; n <= 0; m <= 0; frac <= 0; whole <= 0; y <= 0; end
        else begin
            done <= 1'b0;
            if (start) begin
                exp_r <= is_exp; n <= 5'd0; busy <= 1'b1;
                if (is_exp) begin m <= 32'h40000000; frac <= x[15:0]; whole <= x[31:16]; end
                else begin m <= x << (5'd31 - msb); frac <= 16'd0; whole <= (x <= 0) ? -16'sd32768 : 16'({11'd0, msb}) - 16'sd16; end
            end else if (busy) begin
                n <= n + 5'd1;
                if (n == 5'd16) begin
                    busy <= 1'b0; done <= 1'b1;
                    if (exp_r) y <= (whole >= 16'sd15) ? 32'sh7FFFFFFF : $signed(scaled);
                    else       y <= {whole, (whole == -16'sd32768) ? 16'd0 : frac};
                end else if (exp_r) begin
                    if (frac[15]) m <= product[61:30];
                    frac <= {frac[14:0], 1'b0};
                end else begin                          // squaring doubles the logarithm: the carry out is its next bit
                    m    <= square[63] ? square[63:32] : square[62:31];
                    frac <= {frac[14:0], square[63]};
                end
            end
        end
    end
endmodule
