// One die's router for one network (requests or answers).
//
// Ports 0-3 are the four dies of this package; the port of this die itself is
// its local port. Port 4 is the package-to-package link, used only on the
// gateway die. Messages for the other package go through this package's
// gateway. A message carries its destination die in its low three bits.
module pkg_router
    import pkg_link_pkg::*;
#(
    parameter int unsigned W    = 8,
    parameter logic [2:0]  SELF = 3'd0
)(
    input  logic              clk,
    input  logic              rst_n,
    input  logic [4:0]        in_valid,
    input  logic [4:0][W-1:0] in,
    output logic [4:0]        out_valid,
    output logic [4:0][W-1:0] out
);
    localparam logic [2:0] GW = SELF[2] ? GATEWAY2 : GATEWAY1;

    function automatic logic [2:0] route(input logic [2:0] dst);
        if (dst[2] == SELF[2]) return {1'b0, dst[1:0]};
        if (SELF == GW)        return 3'd4;
        return {1'b0, GW[1:0]};
    endfunction

    logic [4:0]        v, pop;
    logic [4:0][W-1:0] h;
    logic [4:0][2:0]   to;
    genvar p;
    generate
        for (p = 0; p < 5; p++) begin : gen_in
            pkg_fifo #(.W(W), .D(QDEPTH)) u_q (.clk(clk), .rst_n(rst_n), .push(in_valid[p]), .in(in[p]),
                                               .valid(v[p]), .out(h[p]), .pop(pop[p]));
            assign to[p] = route(h[p][2:0]);
        end
    endgenerate

    // each output takes one message per cycle, round robin over the inputs
    logic [4:0][2:0] rr, sel;
    logic [4:0]      any;
    always_comb begin
        pop = '0;
        for (int o = 0; o < 5; o++) begin
            any[o] = 1'b0;
            sel[o] = 3'd0;
            for (int i = 4; i >= 0; i--) begin
                automatic logic [2:0] k = 3'((int'(rr[o]) + i) % 5);
                if (v[k] && to[k] == 3'(o)) begin
                    any[o] = 1'b1;
                    sel[o] = k;
                end
            end
            if (any[o]) pop[sel[o]] = 1'b1;
        end
    end
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            rr        <= '0;
            out_valid <= '0;
        end else begin
            out_valid <= any;
            for (int o = 0; o < 5; o++) if (any[o]) rr[o] <= 3'((int'(sel[o]) + 1) % 5);
        end
    always_ff @(posedge clk)
        for (int o = 0; o < 5; o++) out[o] <= h[sel[o]];
endmodule : pkg_router
