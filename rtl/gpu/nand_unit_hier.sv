// Hierarchical 256-NAND unit: 16 clusters of 16 gates. Each gate operand
// chooses among only 16 sources in one cycle (its cluster's window); every
// other gate of the unit, of the group and every input is one or two
// register stages further away. Values travel with valid flags, so the
// dataflow firing rule (fire once, when both operands are valid) simply
// waits for the farther ones.
//
//   level 0  same cluster            window entry = own gate        +0 cycles
//   level 1  other cluster, same unit export -> unit switch -> import register   +1
//   level 2  other unit of the group export -> unit switch -> net-out register ->
//            group network -> unit switch -> import register          +2
//   inputs   data bits, shared process bits, constants: through the unit
//            switch into an import register                           +1
//
// Cluster c: gates c*16 .. c*16+15, a 16-entry window, I import registers,
// E exports. The unit switch is a crossbar (one value can go to many
// outputs) from XI inputs to XO outputs, all outputs registered:
//   inputs:  exports (C*E), data bits (D), shared-bit ports (S), network
//            inputs (P), constant 0, constant 1
//   outputs: import registers (C*I), network outputs (P)
//
// Configuration (word addresses):
//   0x000 + g          gate g: [3:0] operand A window entry, [7:4] operand B, [31] used
//   0x100 + 16c + e    window entry e of cluster c: [4:0] 0-15 own gate, 16+k import k
//   0x200 + E*c + x    export x of cluster c: [3:0] gate of the cluster (C*E <= 256)
//   0x300 + o          switch output o: [8:0] switch input, [31] enabled (XO <= 256)
//   0x400 + s          shared-bit port s: [9:0] shared bit (S <= 64)
//   0x440 + k          data bits 32k..: values;   0x450 + k: valid flags (D <= 512)
// Reads: 0x800 + w gate outputs 32w..32w+31, 0x810 + w their fired flags.
module nand_unit_hier #(
    parameter int unsigned C  = 16,
    parameter int unsigned K  = 16,
    parameter int unsigned I  = 8,
    parameter int unsigned E  = 12,
    parameter int unsigned S  = 32,
    parameter int unsigned D  = 32,
    parameter int unsigned P  = 128,
    parameter int unsigned SH = 512
)(
    input  logic          clk,
    input  logic          rst_n,
    input  logic          cfg_we,
    input  logic [15:0]   cfg_addr,
    input  logic [31:0]   cfg_data,
    input  logic          go,
    input  logic [SH-1:0] sh_val,
    input  logic [SH-1:0] sh_vld,
    input  logic [P-1:0]  net_in_val,
    input  logic [P-1:0]  net_in_vld,
    output logic [P-1:0]  net_out_val,
    output logic [P-1:0]  net_out_vld,
    input  logic [15:0]   rd_addr,
    output logic [31:0]   rd_data,
    output logic          done
);
    localparam int unsigned G  = C * K;
    localparam int unsigned NI = C * I;
    localparam int unsigned NE = C * E;
    localparam int unsigned XI = NE + D + S + P + 2;
    localparam int unsigned XO = NI + P;
    localparam int unsigned DW = (D + 31) / 32;
    localparam int unsigned GW = (G + 31) / 32;

    // configuration
    logic [G-1:0][3:0]    sel_a, sel_b;
    logic [G-1:0]         used;
    logic [C*16-1:0][4:0] win;
    logic [NE-1:0][3:0]   exs;
    logic [S-1:0][9:0]    shs;
    logic [XO-1:0][8:0]   xs;
    logic [XO-1:0]        xen;
    logic [D-1:0]         dval, dvld;
    // state
    logic [G-1:0]         gval, gfired;
    logic [NI-1:0]        ival, ivld;   // import registers
    logic [P-1:0]         oval, ovld;   // network output registers

    wire [31:0] ca = 32'(cfg_addr);
    wire [31:0] ra = 32'(rd_addr);

    // windows: 16 entries per cluster
    logic [C*16-1:0] wval, wvld;
    always_comb begin
        for (int c = 0; c < int'(C); c++)
            for (int e = 0; e < 16; e++) begin
                automatic int unsigned s = 32'(win[c * 16 + e]);
                wval[c * 16 + e] = 1'b0;
                wvld[c * 16 + e] = 1'b0;
                if (s < K) begin
                    wval[c * 16 + e] = gval[32'(c) * K + s];
                    wvld[c * 16 + e] = gfired[32'(c) * K + s];
                end else if (s - 16 < I && s >= 16) begin
                    wval[c * 16 + e] = ival[32'(c) * I + (s - 16)];
                    wvld[c * 16 + e] = ivld[32'(c) * I + (s - 16)];
                end
            end
    end

    // unit switch inputs, padded to the 512 a 9-bit selector reaches
    logic [NE-1:0] eval_, evld_;
    logic [S-1:0]  spv, spd;
    wire  [1023:0] shv = {{(1024 - SH){1'b0}}, sh_val};   // padded: the selectors are 10 bits
    wire  [1023:0] shd = {{(1024 - SH){1'b0}}, sh_vld};
    always_comb begin
        for (int c = 0; c < int'(C); c++)
            for (int x = 0; x < int'(E); x++) begin
                eval_[32'(c) * E + 32'(x)] = gval[32'(c) * K + 32'(exs[32'(c) * E + 32'(x)])];
                evld_[32'(c) * E + 32'(x)] = gfired[32'(c) * K + 32'(exs[32'(c) * E + 32'(x)])];
            end
        for (int s = 0; s < int'(S); s++) begin
            spv[s] = shv[shs[s]];
            spd[s] = shd[shs[s]];
        end
    end
    wire [511:0] xv = {{(512 - XI){1'b0}}, 1'b1, 1'b0, net_in_val, spv, dval, eval_};
    wire [511:0] xd = {{(512 - XI){1'b0}}, 1'b1, 1'b1, net_in_vld, spd, dvld, evld_};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sel_a <= '0; sel_b <= '0; used <= '0; win <= '0; exs <= '0; shs <= '0; xs <= '0; xen <= '0;
            dval <= '0; dvld <= '0;
            gval <= '0; gfired <= '0; ival <= '0; ivld <= '0; oval <= '0; ovld <= '0;
        end else begin
            if (go) begin
                // a new run: nothing has fired, and no register holds a value of the last run
                gfired <= '0;
                ivld   <= '0;
                ovld   <= '0;
            end else begin
                for (int g = 0; g < int'(G); g++) begin
                    automatic int unsigned c = 32'(g) / K;
                    if (used[g] && !gfired[g] && wvld[c * 16 + 32'(sel_a[g])] && wvld[c * 16 + 32'(sel_b[g])]) begin
                        gval[g]   <= ~(wval[c * 16 + 32'(sel_a[g])] & wval[c * 16 + 32'(sel_b[g])]);
                        gfired[g] <= 1'b1;
                    end
                end
                for (int o = 0; o < int'(NI); o++) begin
                    ival[o] <= xen[o] & xv[xs[o]];
                    ivld[o] <= xen[o] & xd[xs[o]];
                end
                for (int o = 0; o < int'(P); o++) begin
                    oval[o] <= xen[32'(o) + NI] & xv[xs[32'(o) + NI]];
                    ovld[o] <= xen[32'(o) + NI] & xd[xs[32'(o) + NI]];
                end
            end
            if (cfg_we) begin
                if (ca < G) begin
                    sel_a[ca] <= cfg_data[3:0];
                    sel_b[ca] <= cfg_data[7:4];
                    used[ca]  <= cfg_data[31];
                end else if (ca >= 32'h100 && ca < 32'h100 + C * 16) begin
                    win[ca - 32'h100] <= cfg_data[4:0];
                end else if (ca >= 32'h200 && ca < 32'h200 + NE) begin
                    exs[ca - 32'h200] <= cfg_data[3:0];
                end else if (ca >= 32'h300 && ca < 32'h300 + XO) begin
                    xs[ca - 32'h300]  <= cfg_data[8:0];
                    xen[ca - 32'h300] <= cfg_data[31];
                end else if (ca >= 32'h400 && ca < 32'h400 + S) begin
                    shs[ca - 32'h400] <= cfg_data[9:0];
                end else if (ca >= 32'h440 && ca < 32'h440 + DW) begin
                    for (int b = 0; b < 32; b++)
                        if (32 * (ca - 32'h440) + 32'(b) < D) dval[32 * (ca - 32'h440) + 32'(b)] <= cfg_data[b];
                end else if (ca >= 32'h450 && ca < 32'h450 + DW) begin
                    for (int b = 0; b < 32; b++)
                        if (32 * (ca - 32'h450) + 32'(b) < D) dvld[32 * (ca - 32'h450) + 32'(b)] <= cfg_data[b];
                end
            end
        end
    end

    assign net_out_val = oval;
    assign net_out_vld = ovld;
    assign done = &(gfired | ~used);

    always_comb begin
        rd_data = '0;
        if (ra >= 32'h800 && ra < 32'h800 + GW) begin
            for (int b = 0; b < 32; b++)
                if (32 * (ra - 32'h800) + 32'(b) < G) rd_data[b] = gval[32 * (ra - 32'h800) + 32'(b)];
        end else if (ra >= 32'h810 && ra < 32'h810 + GW) begin
            for (int b = 0; b < 32; b++)
                if (32 * (ra - 32'h810) + 32'(b) < G) rd_data[b] = gfired[32 * (ra - 32'h810) + 32'(b)];
        end
    end
endmodule : nand_unit_hier
