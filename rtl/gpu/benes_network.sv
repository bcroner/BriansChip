// Beneš network of N ports (N a power of 2, at least 2): routes any
// permutation of its inputs to its outputs, set by one bit per 2x2 switch
// (1 = crossed). Each port carries a value and its valid flag.
// Built recursively: a column of N/2 input switches, an upper and a lower
// network of N/2 ports, a column of N/2 output switches. Input switch i
// sends its top output to input i of the upper network and its bottom output
// to input i of the lower one; output switch j takes its top input from
// output j of the upper network and its bottom input from output j of the
// lower one.
// Configuration bits, in order: input column (N/2), upper network, lower
// network, output column (N/2); N/2 * (2 log2 N - 1) bits in all.
module benes_network #(
    parameter int unsigned N = 8,
    parameter int unsigned CFG = (N / 2) * (2 * $clog2(N) - 1)
)(
    input  logic [N-1:0]   in_val,
    input  logic [N-1:0]   in_vld,
    input  logic [CFG-1:0] cfg,
    output logic [N-1:0]   out_val,
    output logic [N-1:0]   out_vld
);
    generate
        if (N == 2) begin : g_leaf
            assign out_val = cfg[0] ? {in_val[0], in_val[1]} : in_val;
            assign out_vld = cfg[0] ? {in_vld[0], in_vld[1]} : in_vld;
        end else begin : g_rec
            localparam int unsigned H = N / 2;
            localparam int unsigned SUB = (H / 2) * (2 * $clog2(H) - 1);
            logic [H-1:0] up_iv, up_id, lo_iv, lo_id, up_ov, up_od, lo_ov, lo_od;
            for (genvar i = 0; i < int'(H); i++) begin : g_in
                assign up_iv[i] = cfg[i] ? in_val[2 * i + 1] : in_val[2 * i];
                assign up_id[i] = cfg[i] ? in_vld[2 * i + 1] : in_vld[2 * i];
                assign lo_iv[i] = cfg[i] ? in_val[2 * i]     : in_val[2 * i + 1];
                assign lo_id[i] = cfg[i] ? in_vld[2 * i]     : in_vld[2 * i + 1];
            end
            benes_network #(.N(H), .CFG(SUB)) u_up (.in_val(up_iv), .in_vld(up_id), .cfg(cfg[H + SUB - 1 : H]),
                                                    .out_val(up_ov), .out_vld(up_od));
            benes_network #(.N(H), .CFG(SUB)) u_lo (.in_val(lo_iv), .in_vld(lo_id), .cfg(cfg[H + 2 * SUB - 1 : H + SUB]),
                                                    .out_val(lo_ov), .out_vld(lo_od));
            for (genvar j = 0; j < int'(H); j++) begin : g_out
                localparam int unsigned B = H + 2 * SUB + j;
                assign out_val[2 * j]     = cfg[B] ? lo_ov[j] : up_ov[j];
                assign out_vld[2 * j]     = cfg[B] ? lo_od[j] : up_od[j];
                assign out_val[2 * j + 1] = cfg[B] ? up_ov[j] : lo_ov[j];
                assign out_vld[2 * j + 1] = cfg[B] ? up_od[j] : lo_od[j];
            end
        end
    endgenerate
endmodule : benes_network
