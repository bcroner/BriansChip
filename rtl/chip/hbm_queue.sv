// One HBM pseudo-channel's request queue (first in, first out).
module hbm_queue #(
    parameter int unsigned QD  = 8,
    parameter int unsigned CAW = 32,
    parameter int unsigned TW  = 4
)(
    input  logic           clk,
    input  logic           rst_n,
    input  logic           push,
    output logic           full,
    input  logic           in_we,
    input  logic [CAW-1:0] in_addr,
    input  logic [511:0]   in_data,
    input  logic [63:0]    in_mask,
    input  logic [TW-1:0]  in_tag,
    output logic           valid,
    input  logic           ready,
    output logic           out_we,
    output logic [CAW-1:0] out_addr,
    output logic [511:0]   out_data,
    output logic [63:0]    out_mask,
    output logic [TW-1:0]  out_tag
);
    localparam int unsigned QB = $clog2(QD);
    logic [QD-1:0]          we;
    logic [QD-1:0][CAW-1:0] addr;
    logic [QD-1:0][511:0]   data;
    logic [QD-1:0][63:0]    mask;
    logic [QD-1:0][TW-1:0]  tag;
    logic [QB:0]            cnt;
    logic [QB-1:0]          head, tail;
    wire                    pop = valid && ready;

    assign full     = cnt == (QB+1)'(QD);
    assign valid    = cnt != '0;
    assign out_we   = we[head];
    assign out_addr = addr[head];
    assign out_data = data[head];
    assign out_mask = mask[head];
    assign out_tag  = tag[head];

    always_ff @(posedge clk) begin
        if (push) begin
            we[tail]   <= in_we;
            addr[tail] <= in_addr;
            data[tail] <= in_data;
            mask[tail] <= in_mask;
            tag[tail]  <= in_tag;
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cnt  <= '0;
            head <= '0;
            tail <= '0;
        end else begin
            if (push) tail <= tail + 1'b1;
            if (pop)  head <= head + 1'b1;
            cnt <= cnt + (QB+1)'(push) - (QB+1)'(pop);
        end
    end
endmodule : hbm_queue
