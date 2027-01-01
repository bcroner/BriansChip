// One L1 cache array: 4 KB, direct mapped, 32-byte lines, read in the cycle the address arrives.
// Used for both the instruction and the (write-through) data side. A chip would put SRAM here.
module omnibus_l1 #(
    parameter int PAW = 32                 // physical address bits
)(
    input  logic         clk,
    input  logic         rst_n,

    input  logic [PAW-1:5] raddr,
    output logic         hit,
    output logic [255:0] line,

    // the bus side has one port: a fill, a write by this hart, or a write by another
    input  logic [PAW-1:5] maddr,
    input  logic         fill,
    input  logic         update,           // if the line is here, write these bytes into it
    input  logic         invalidate,       // if the line is here, drop it
    input  logic [255:0] wdata,
    input  logic [31:0]  wstrb             // for update
);
    logic [255:0] data [0:127];
    logic [PAW-13:0] tag [0:127];
    logic [127:0] valid;
    logic         mhit;
    assign hit  = valid[raddr[11:5]] && (tag[raddr[11:5]] == raddr[PAW-1:12]);
    assign line = data[raddr[11:5]];
    assign mhit = (tag[maddr[11:5]] == maddr[PAW-1:12]);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) valid <= 128'd0;
        else if (fill) valid[maddr[11:5]] <= 1'b1;
        else if (invalidate && mhit) valid[maddr[11:5]] <= 1'b0;
    end
    always_ff @(posedge clk) begin
        if (fill) tag[maddr[11:5]] <= maddr[PAW-1:12];
        for (int b = 0; b < 32; b = b + 1)
            if (fill || (update && mhit && wstrb[b])) data[maddr[11:5]][b*8 +: 8] <= wdata[b*8 +: 8];
    end
endmodule
