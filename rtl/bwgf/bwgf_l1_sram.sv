`timescale 1ns/1ps
// 256K x 64-bit scratchpad, one read and one write port. Read data is registered: an address
// presented in cycle n is answered in cycle n+1. The command processor runs one unit at a time,
// so the units share the ports by simple priority.
module bwgf_l1_sram (
    input  logic        clk,
    input  logic        we,
    input  logic [17:0] waddr,
    input  logic [63:0] wdata,
    input  logic [17:0] raddr,
    output logic [63:0] rdata
);
    logic [63:0] mem [0:262143];
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        rdata <= mem[raddr];
    end
endmodule
