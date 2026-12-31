// One direction of a die-to-die or package-to-package link: LAT cycles of
// delay. Stands in for the PHY and controller IP (PCIe 6.0 or UCIe).
module pkg_link #(
    parameter int unsigned W   = 8,
    parameter int unsigned LAT = 4
)(
    input  logic         clk,
    input  logic         rst_n,
    input  logic         in_valid,
    input  logic [W-1:0] in,
    output logic         out_valid,
    output logic [W-1:0] out
);
    logic [LAT-1:0]        v;
    logic [LAT-1:0][W-1:0] d;
    assign out_valid = v[LAT-1];
    assign out       = d[LAT-1];
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) v <= '0;
        else        v <= LAT'({v, in_valid});
    always_ff @(posedge clk) begin
        d[0] <= in;
        for (int i = 1; i < int'(LAT); i++) d[i] <= d[i-1];
    end
endmodule : pkg_link
