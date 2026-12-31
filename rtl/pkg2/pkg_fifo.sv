// Small first-in first-out queue used at the receiving end of die links.
module pkg_fifo #(
    parameter int unsigned W = 8,
    parameter int unsigned D = 8
)(
    input  logic         clk,
    input  logic         rst_n,
    input  logic         push,
    input  logic [W-1:0] in,
    output logic         valid,
    output logic [W-1:0] out,
    input  logic         pop
);
    localparam int unsigned B = $clog2(D);
    logic [W-1:0] mem [D];
    logic [B-1:0] rd, wr;
    logic [B:0]   cnt;
    assign valid = cnt != '0;
    assign out   = mem[rd];
    always_ff @(posedge clk) if (push) mem[wr] <= in;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            rd  <= '0;
            wr  <= '0;
            cnt <= '0;
        end else begin
            if (push) wr <= wr + 1'b1;
            if (pop && valid) rd <= rd + 1'b1;
            cnt <= cnt + (B+1)'(push) - (B+1)'(pop && valid);
        end
`ifndef SYNTHESIS
    always_ff @(posedge clk)
        if (push && cnt == (B+1)'(D)) $fatal(1, "pkg_fifo overflow");
`endif
endmodule : pkg_fifo
