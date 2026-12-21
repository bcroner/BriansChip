// 256-NAND unit with an internal crossbar: each gate operand can read any of
// the unit's gate outputs, its P network inputs, its D data bits or a
// constant 0 / 1. Gates fire dataflow style: a configured gate fires once,
// in the first cycle both of its operands are valid, and its result is
// registered (so any wiring, even a loop, is safe: a loop just never fires).
//
// Sources (index into the operand selectors):
//   0 .. GATES-1             gate outputs
//   GATES .. GATES+P-1       network inputs
//   GATES+P .. GATES+P+D-1   data bits
//   GATES+P+D                constant 0
//   GATES+P+D+1              constant 1
//   GATES+P+D+2 .. +SH-1     the group's shared process bits (read by every unit)
// A network output port carries one gate output or data bit (index < GATES:
// gate; otherwise data bit index - GATES), never a network input, so no path
// through the network is combinational from end to end.
//
// Configuration (word writes, address = word index):
//   0x000 + g  gate g: [9:0] operand A source, [25:16] operand B source, [31] used
//   0x100 + p  output port p (P <= 128): [9:0] source (gate, or GATES + data index), [31] enabled
//   0x180 + k  data bits 32k..32k+31: values (D <= 512)
//   0x190 + k  data bits 32k..32k+31: valid flags
// Reads: 0x200 + w gate outputs 32w..32w+31, 0x210 + w their fired flags.
module nand_unit_xbar #(
    parameter int unsigned GATES = 256,
    parameter int unsigned P     = 128,
    parameter int unsigned D     = 32,
    parameter int unsigned SH    = 512
)(
    input  logic          clk,
    input  logic          rst_n,
    input  logic          cfg_we,
    input  logic [15:0]   cfg_addr,
    input  logic [31:0]   cfg_data,
    input  logic          go,          // start a run: clear every gate's fired flag
    input  logic [SH-1:0] sh_val,      // shared process bits of the group
    input  logic [SH-1:0] sh_vld,
    input  logic [P-1:0]  net_in_val,
    input  logic [P-1:0]  net_in_vld,
    output logic [P-1:0]  net_out_val,
    output logic [P-1:0]  net_out_vld,
    input  logic [15:0]   rd_addr,
    output logic [31:0]   rd_data,
    output logic          done         // every configured gate has fired
);
    localparam int unsigned SRC = GATES + P + D + 2 + SH;
    localparam int unsigned OSRC = GATES + D;
    localparam int unsigned DW = (D + 31) / 32;
    localparam int unsigned GW = (GATES + 31) / 32;

    logic [GATES-1:0][9:0] sel_a;
    logic [GATES-1:0][9:0] sel_b;
    logic [GATES-1:0]      used;
    logic [P-1:0][9:0]     psel;
    logic [P-1:0]     pen;
    logic [D-1:0]     dval, dvld;
    logic [GATES-1:0] gval, gfired;

    // padded to the 1,024 entries a 10-bit selector reaches; padding is never valid
    wire [1023:0] s_val = {{(1024 - SRC){1'b0}}, sh_val, 1'b1, 1'b0, dval, net_in_val, gval};
    wire [1023:0] s_vld = {{(1024 - SRC){1'b0}}, sh_vld, 1'b1, 1'b1, dvld, net_in_vld, gfired};
    wire [1023:0] o_val = {{(1024 - OSRC){1'b0}}, dval, gval};
    wire [1023:0] o_vld = {{(1024 - OSRC){1'b0}}, dvld, gfired};
    wire [31:0]   ca = 32'(cfg_addr);
    wire [31:0]   ra = 32'(rd_addr);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            used   <= '0;
            pen    <= '0;
            dval   <= '0;
            dvld   <= '0;
            gval   <= '0;
            gfired <= '0;
            sel_a  <= '0;
            sel_b  <= '0;
            psel   <= '0;
        end else begin
            if (go) begin
                gfired <= '0;
            end else begin
                for (int g = 0; g < int'(GATES); g++) begin
                    if (used[g] && !gfired[g] && s_vld[sel_a[g]] && s_vld[sel_b[g]]) begin
                        gval[g]   <= ~(s_val[sel_a[g]] & s_val[sel_b[g]]);
                        gfired[g] <= 1'b1;
                    end
                end
            end
            if (cfg_we) begin
                if (ca < GATES) begin
                    sel_a[ca] <= cfg_data[9:0];
                    sel_b[ca] <= cfg_data[25:16];
                    used[ca]  <= cfg_data[31];
                end else if (ca >= 32'h100 && ca < 32'h100 + P) begin
                    psel[ca - 32'h100] <= cfg_data[9:0];
                    pen[ca - 32'h100]  <= cfg_data[31];
                end else if (ca >= 32'h180 && ca < 32'h180 + DW) begin
                    for (int b = 0; b < 32; b++)
                        if (32 * (ca - 32'h180) + 32'(b) < D) dval[32 * (ca - 32'h180) + 32'(b)] <= cfg_data[b];
                end else if (ca >= 32'h190 && ca < 32'h190 + DW) begin
                    for (int b = 0; b < 32; b++)
                        if (32 * (ca - 32'h190) + 32'(b) < D) dvld[32 * (ca - 32'h190) + 32'(b)] <= cfg_data[b];
                end
            end
        end
    end

    always_comb begin
        for (int p = 0; p < int'(P); p++) begin
            net_out_val[p] = pen[p] & o_val[psel[p]];
            net_out_vld[p] = pen[p] & o_vld[psel[p]];
        end
    end

    assign done = &(gfired | ~used);

    always_comb begin
        rd_data = '0;
        if (ra >= 32'h200 && ra < 32'h200 + GW) begin
            for (int b = 0; b < 32; b++)
                if (32 * (ra - 32'h200) + 32'(b) < GATES) rd_data[b] = gval[32 * (ra - 32'h200) + 32'(b)];
        end else if (ra >= 32'h210 && ra < 32'h210 + GW) begin
            for (int b = 0; b < 32; b++)
                if (32 * (ra - 32'h210) + 32'(b) < GATES) rd_data[b] = gfired[32 * (ra - 32'h210) + 32'(b)];
        end
    end
endmodule : nand_unit_xbar
