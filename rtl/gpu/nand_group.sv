// HIER = 0: crossbar units (nand_unit_xbar.sv); HIER = 1: hierarchical units
// (nand_unit_hier.sv: 16-source windows, more cycles to reach farther gates).
//
// A group of UNITS crossbar NAND units (256 in the architecture: 65,536 NAND
// gates) joined by a Beneš network, so any gate can feed any other gate of
// the group, and all of them work on one process.
//
// Network: unit u's output port p is network input u*P + p; network output
// v*P + q is unit v's input port q. The switch settings come from the group
// compiler (sim/group_mapper.hpp), which routes the program's cross-unit
// signals as one permutation.
//
// Process: the group belongs to the process in `pid` (0 = free). A
// configuration write is accepted only when the group is free or cfg_pid
// matches; the owner releases the group by writing 0 to the pid register.
//
// Configuration and reads (word addresses):
//   [31:24] = 0: unit [23:16], unit-local address [15:0] (see nand_unit_xbar)
//   [31:24] = 1: group registers:
//       0x0000 + k   network switch bits 32k..32k+31
//       0xE000 + k   shared process bits 32k..32k+31: values (every unit reads them)
//       0xE100 + k   shared process bits 32k..32k+31: valid flags
//       0xFF00       pid (write: new owner; read: owner)
//       0xFF01       write: bit 0 starts a run; read: bit 0 done
module nand_group #(
    parameter int unsigned UNITS = 256,
    parameter int unsigned GATES = 256,
    parameter int unsigned P     = 128,
    parameter int unsigned D     = 32,
    parameter int unsigned SH    = 512,
    parameter int unsigned HIER  = 0,
    parameter int unsigned HE    = 12    // hierarchical units: exports per cluster (12 by default; 16 also works)
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_we,
    input  logic [31:0] cfg_addr,
    input  logic [31:0] cfg_data,
    input  logic [15:0] cfg_pid,
    input  logic [31:0] rd_addr,
    output logic [31:0] rd_data,
    output logic        done,
    output logic [15:0] pid
);
    localparam int unsigned N = UNITS * P;
    localparam int unsigned NCFG = (N / 2) * (2 * $clog2(N) - 1);
    localparam int unsigned NW = (NCFG + 31) / 32;

    localparam int unsigned SHW = (SH + 31) / 32;
    logic [NCFG-1:0] net_cfg;
    logic [SH-1:0]   sh_val, sh_vld;
    wire  [31:0]     ga = 32'(cfg_addr[15:0]);
    logic            go;
    wire allowed = cfg_we && (pid == 16'd0 || cfg_pid == pid);
    wire is_group = cfg_addr[31:24] == 8'd1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            /* verilator lint_off WIDTHCONCAT */   // the switch settings are one wide vector (102,400 bits at 256 units)
            net_cfg <= '0;
            /* verilator lint_on WIDTHCONCAT */
            pid     <= '0;
            go      <= 1'b0;
            sh_val  <= '0;
            sh_vld  <= '0;
        end else begin
            go <= 1'b0;
            if (allowed && is_group) begin
                if (cfg_addr[15:0] == 16'hFF00) pid <= cfg_data[15:0];
                else if (cfg_addr[15:0] == 16'hFF01) go <= cfg_data[0];
                else if (ga >= 32'hE000 && ga < 32'hE000 + SHW)
                    for (int b = 0; b < 32; b++) begin
                        if (32 * (ga - 32'hE000) + 32'(b) < SH) sh_val[32 * (ga - 32'hE000) + 32'(b)] <= cfg_data[b];
                    end
                else if (ga >= 32'hE100 && ga < 32'hE100 + SHW)
                    for (int b = 0; b < 32; b++) begin
                        if (32 * (ga - 32'hE100) + 32'(b) < SH) sh_vld[32 * (ga - 32'hE100) + 32'(b)] <= cfg_data[b];
                    end
                else if (32'(cfg_addr[15:0]) < NW)
                    for (int b = 0; b < 32; b++)
                        if (32 * 32'(cfg_addr[15:0]) + 32'(b) < NCFG) net_cfg[32 * 32'(cfg_addr[15:0]) + 32'(b)] <= cfg_data[b];
            end
        end
    end

    logic [N-1:0] nin_val, nin_vld, nout_val, nout_vld;
    logic [UNITS-1:0] unit_done;
    logic [31:0] unit_rd [UNITS];

    benes_network #(.N(N)) u_net (.in_val(nin_val), .in_vld(nin_vld), .cfg(net_cfg), .out_val(nout_val), .out_vld(nout_vld));

    for (genvar u = 0; u < int'(UNITS); u++) begin : g_unit
        wire sel_w = allowed && cfg_addr[31:24] == 8'd0 && 32'(cfg_addr[23:16]) == u;
        if (HIER != 0) begin : g_hier
            nand_unit_hier #(.D(D), .P(P), .SH(SH), .E(HE)) u_unit (
                .clk(clk), .rst_n(rst_n),
                .cfg_we(sel_w), .cfg_addr(cfg_addr[15:0]), .cfg_data(cfg_data), .go(go),
                .sh_val(sh_val), .sh_vld(sh_vld),
                .net_in_val(nout_val[u * P +: P]), .net_in_vld(nout_vld[u * P +: P]),
                .net_out_val(nin_val[u * P +: P]), .net_out_vld(nin_vld[u * P +: P]),
                .rd_addr(rd_addr[15:0]), .rd_data(unit_rd[u]), .done(unit_done[u])
            );
        end else begin : g_xbar
            nand_unit_xbar #(.GATES(GATES), .P(P), .D(D), .SH(SH)) u_unit (
                .clk(clk), .rst_n(rst_n),
                .cfg_we(sel_w), .cfg_addr(cfg_addr[15:0]), .cfg_data(cfg_data), .go(go),
                .sh_val(sh_val), .sh_vld(sh_vld),
                .net_in_val(nout_val[u * P +: P]), .net_in_vld(nout_vld[u * P +: P]),
                .net_out_val(nin_val[u * P +: P]), .net_out_vld(nin_vld[u * P +: P]),
                .rd_addr(rd_addr[15:0]), .rd_data(unit_rd[u]), .done(unit_done[u])
            );
        end
    end

    assign done = &unit_done;

    always_comb begin
        rd_data = '0;
        if (rd_addr[31:24] == 8'd0) begin
            for (int u = 0; u < int'(UNITS); u++)
                if (32'(rd_addr[23:16]) == 32'(u)) rd_data = unit_rd[u];
        end else if (rd_addr[31:24] == 8'd1) begin
            if (rd_addr[15:0] == 16'hFF00) rd_data = {16'd0, pid};
            else if (rd_addr[15:0] == 16'hFF01) rd_data = {31'd0, done};
            else if (32'(rd_addr[15:0]) < NW)
                for (int b = 0; b < 32; b++)
                    if (32 * 32'(rd_addr[15:0]) + 32'(b) < NCFG) rd_data[b] = net_cfg[32 * 32'(rd_addr[15:0]) + 32'(b)];
        end
    end
endmodule : nand_group
