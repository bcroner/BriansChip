// 32 x 64-bit registers, three read ports, two write ports. Port 1 wins if both write one register.
module omnibus_regfile (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [4:0]  ra, rb, rc,
    output logic [63:0] qa, qb, qc,
    input  logic        we0, we1,
    input  logic [4:0]  wa0, wa1,
    input  logic [63:0] wd0, wd1
);
    logic [63:0] r [0:31];
    assign qa = r[ra];
    assign qb = r[rb];
    assign qc = r[rc];
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) for (int i = 0; i < 32; i = i + 1) r[i] <= 64'd0;
        else begin
            if (we0) r[wa0] <= wd0;
            if (we1) r[wa1] <= wd1;
        end
    end
endmodule
