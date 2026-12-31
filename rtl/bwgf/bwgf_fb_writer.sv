`timescale 1ns/1ps
// Framebuffer write queue. Turns 32-bit pixel writes into 64-bit bus writes with byte
// strobes, and holds each one until the bus takes it (fb_wr_req && fb_wr_ready).
module bwgf_fb_writer (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        px_req,
    input  logic [63:0] px_addr,
    input  logic [31:0] px_data,
    output logic        px_ready,     // room for this push and the one already in the pipe
    output logic        idle,
    output logic        fb_wr_req,
    output logic [63:0] fb_wr_addr,
    output logic [63:0] fb_wr_data,
    output logic [7:0]  fb_wr_strb,
    input  logic        fb_wr_ready
);
    logic [95:0] q [0:7];
    logic [2:0]  wp, rp;
    logic [3:0]  n;

    wire [95:0] head = q[rp];
    wire        pop  = fb_wr_req && fb_wr_ready;
    assign fb_wr_req  = (n != 4'd0);
    assign fb_wr_addr = {head[95:35], 3'b000};
    assign fb_wr_data = {head[31:0], head[31:0]};
    assign fb_wr_strb = head[34] ? 8'hF0 : 8'h0F;
    assign px_ready   = (n < 4'd6);
    assign idle       = (n == 4'd0) && !px_req;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin wp <= '0; rp <= '0; n <= '0; end
        else begin
            if (px_req) begin q[wp] <= {px_addr, px_data}; wp <= wp + 3'd1; end
            if (pop) rp <= rp + 3'd1;
            n <= n + 4'(px_req) - 4'(pop);
        end
    end
endmodule
