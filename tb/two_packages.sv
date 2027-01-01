// Both packages, for simulation: package 2 in full, and package 1's BriansArch
// die (brians_chip) with its links, behind the routers of the CPU die. Requests to package 1's other three
// dies are answered with all ones here; tb/tb_eight_dies.cpp has them, with
// bcroner/BriansBonerCores' own package.
module two_packages
    import pkg_link_pkg::*;
#(
    parameter int unsigned NCH      = 4,
    parameter int unsigned LANES    = 8,
    parameter int unsigned DIE_LAT  = 4,
    parameter int unsigned PKG_LAT  = 20,
    parameter int unsigned GROUPS   = 1,
    parameter int unsigned UNITS    = 32,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,
    localparam int unsigned CAW     = $clog2(RAM_BYTES / 64'd64 / 64'(NCH)),
    localparam int unsigned OTW     = 1,
    localparam int unsigned GTW     = $clog2(LANES + 3),
    localparam int unsigned ATW     = 4               // brians_chip with DMA_CH = 1, LANES = 4
)(
    input  logic                            clk,
    input  logic                            rst_n,
    // memories: 0, 1 BriansOmnibus, 2, 3 BWGFGPU, 4 BriansArch; tags widened to 8 bits
    output logic [4:0][NCH-1:0]             mem_req_valid,
    output logic [4:0][NCH-1:0]             mem_req_we,
    output logic [4:0][NCH-1:0][31:0]       mem_req_addr,
    output logic [4:0][NCH-1:0][511:0]      mem_req_wdata,
    output logic [4:0][NCH-1:0][63:0]       mem_req_wmask,
    output logic [4:0][NCH-1:0][7:0]        mem_req_tag,
    input  logic [4:0][NCH-1:0]             mem_rsp_valid,
    input  logic [4:0][NCH-1:0][7:0]        mem_rsp_tag,
    input  logic [4:0][NCH-1:0][511:0]      mem_rsp_rdata,
    output logic [1:0]                      scr_hsync,
    output logic [1:0]                      scr_vsync,
    output logic [1:0]                      scr_de,
    output logic [1:0][2:0][9:0]            scr_tmds,
    output logic [2:0]                      uart_valid,   // 2 = BriansArch die
    output logic [2:0][7:0]                 uart_data,
    output logic [2:0]                      exit_valid,
    output logic [2:0][31:0]                exit_code,   // 0x5555 = pass; the BriansArch die gives 0
    output logic [31:0]                     x_req_21,     // requests seen on the package link
    output logic [31:0]                     x_req_12
);
    // ---------------- package 2 ----------------
    logic                a2_qv, b2_qv, a2_sv, b2_sv, a1_qv, b1_qv, a1_sv, b1_sv;
    logic [REQ_W-1:0]    a2_q, b2_q, a1_q, b1_q;
    logic [RSP_W-1:0]    a2_s, b2_s, a1_s, b1_s;
    logic [3:0][NCH-1:0][CAW-1:0] p2_addr;
    logic [1:0][NCH-1:0][OTW-1:0] cq, cs;
    logic [1:0][NCH-1:0][GTW-1:0] gq, gs;
    logic [1:0][3:0]     retired;
    logic [1:0][2:0]     i2s;
    package2 #(.NCH(NCH), .LANES(LANES), .DIE_LAT(DIE_LAT), .RAM_BYTES(RAM_BYTES)) u_p2 (
        .clk(clk), .rst_n(rst_n),
        .x_tx_req_valid(a2_qv), .x_tx_req(a2_q), .x_rx_req_valid(b2_qv), .x_rx_req(b2_q),
        .x_tx_rsp_valid(a2_sv), .x_tx_rsp(a2_s), .x_rx_rsp_valid(b2_sv), .x_rx_rsp(b2_s),
        .mem_req_valid(mem_req_valid[3:0]), .mem_req_ready('1), .mem_req_we(mem_req_we[3:0]), .mem_req_addr(p2_addr),
        .mem_req_wdata(mem_req_wdata[3:0]), .mem_req_wmask(mem_req_wmask[3:0]), .cpu_req_tag(cq), .gpu_req_tag(gq),
        .mem_rsp_valid(mem_rsp_valid[3:0]), .cpu_rsp_tag(cs), .gpu_rsp_tag(gs), .mem_rsp_rdata(mem_rsp_rdata[3:0]),
        .scr_hsync(scr_hsync), .scr_vsync(scr_vsync), .scr_de(scr_de), .scr_tmds(scr_tmds), .i2s(i2s),
        .uart_tx_valid(uart_valid[1:0]), .uart_tx_data(uart_data[1:0]), .exit_valid(exit_valid[1:0]),
        .exit_code(exit_code[1:0]), .retired(retired));

    // ---------------- package-to-package link ----------------
    pkg_link #(.W(REQ_W), .LAT(PKG_LAT)) u_q21 (.clk(clk), .rst_n(rst_n), .in_valid(a2_qv), .in(a2_q), .out_valid(b1_qv), .out(b1_q));
    pkg_link #(.W(RSP_W), .LAT(PKG_LAT)) u_s21 (.clk(clk), .rst_n(rst_n), .in_valid(a2_sv), .in(a2_s), .out_valid(b1_sv), .out(b1_s));
    pkg_link #(.W(REQ_W), .LAT(PKG_LAT)) u_q12 (.clk(clk), .rst_n(rst_n), .in_valid(a1_qv), .in(a1_q), .out_valid(b2_qv), .out(b2_q));
    pkg_link #(.W(RSP_W), .LAT(PKG_LAT)) u_s12 (.clk(clk), .rst_n(rst_n), .in_valid(a1_sv), .in(a1_s), .out_valid(b2_sv), .out(b2_s));
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            x_req_21 <= '0;
            x_req_12 <= '0;
        end else begin
            x_req_21 <= x_req_21 + 32'(a2_qv);
            x_req_12 <= x_req_12 + 32'(a1_qv);
        end

    // ---------------- package 1: BriansArch ----------------
    localparam int unsigned ME = 32'(DIE_ARCH[1:0]);
    logic [4:0]            tqv, rqv, tsv, rsv, ctqv, crqv, ctsv, crsv;
    logic [4:0][REQ_W-1:0] tq, rq, ctq, crq;
    logic [4:0][RSP_W-1:0] ts, rs, cts, crs;
    // The CPU die holds the package link. Here only its routers are present;
    // a request for the die itself reads all ones.
    localparam int unsigned CD = 32'(DIE_CPU[1:0]);
    logic c_req;
    logic [2:0] c_unused;
    logic [63:0] c_a, c_d, c_m;
    logic [511:0] c_w, c_r;
    logic [7:0] c_b;
    pkg_port #(.SELF(DIE_CPU), .INGRESS_IO(1'b1), .RAM_BYTES(RAM_BYTES)) u_cpu_port (
        .clk(clk), .rst_n(rst_n),
        .tx_req_valid(ctqv), .tx_req(ctq), .rx_req_valid(crqv), .rx_req(crq),
        .tx_rsp_valid(ctsv), .tx_rsp(cts), .rx_rsp_valid(crsv), .rx_rsp(crs),
        .eg_req(1'b0), .eg_we(1'b0), .eg_line(1'b0), .eg_addr('0), .eg_wdata('0), .eg_wmask('0), .eg_wline('0), .eg_lmask('0),
        .eg_ack(c_unused[0]), .eg_rline(c_r),
        .in_req(c_req), .in_we(c_unused[1]), .in_line(c_unused[2]), .in_addr(c_a), .in_wdata(c_d), .in_wmask(c_b), .in_wline(c_w),
        .in_lmask(c_m), .in_gnt(c_req), .in_rdata('1), .in_rline('1));
    assign a1_qv   = ctqv[4];
    assign a1_q    = ctq[4];
    assign a1_sv   = ctsv[4];
    assign a1_s    = cts[4];
    assign crqv[4] = b1_qv;
    assign crq[4]  = b1_q;
    assign crsv[4] = b1_sv;
    assign crs[4]  = b1_s;
    logic                  eq, ew, el, ea, iq, iw, il, ig;
    logic [63:0]           eaddr, ewd, iaddr, iwd, ird;
    logic [7:0]            ewm, iwm;
    logic [511:0]          erl, irl, iwl;
    logic [63:0]           ilm;
    pkg_port #(.SELF(DIE_ARCH), .INGRESS_IO(1'b1), .RAM_BYTES(RAM_BYTES)) u_port (
        .clk(clk), .rst_n(rst_n),
        .tx_req_valid(tqv), .tx_req(tq), .rx_req_valid(rqv), .rx_req(rq),
        .tx_rsp_valid(tsv), .tx_rsp(ts), .rx_rsp_valid(rsv), .rx_rsp(rs),
        .eg_req(eq), .eg_we(ew), .eg_line(el), .eg_addr(eaddr), .eg_wdata(ewd), .eg_wmask(ewm), .eg_wline('0), .eg_lmask('0), .eg_ack(ea), .eg_rline(erl),
        .in_req(iq), .in_we(iw), .in_line(il), .in_addr(iaddr), .in_wdata(iwd), .in_wmask(iwm), .in_wline(iwl), .in_lmask(ilm), .in_gnt(ig),
        .in_rdata(ird), .in_rline(irl));
    assign rqv[4] = 1'b0;
    assign rq[4]  = '0;
    assign rsv[4] = 1'b0;
    assign rs[4]  = '0;
    // the link between the two dies
    pkg_link #(.W(REQ_W), .LAT(DIE_LAT)) u_cq (.clk(clk), .rst_n(rst_n), .in_valid(ctqv[ME]), .in(ctq[ME]), .out_valid(rqv[CD]), .out(rq[CD]));
    pkg_link #(.W(RSP_W), .LAT(DIE_LAT)) u_cs (.clk(clk), .rst_n(rst_n), .in_valid(ctsv[ME]), .in(cts[ME]), .out_valid(rsv[CD]), .out(rs[CD]));
    pkg_link #(.W(REQ_W), .LAT(DIE_LAT)) u_aq (.clk(clk), .rst_n(rst_n), .in_valid(tqv[CD]), .in(tq[CD]), .out_valid(crqv[ME]), .out(crq[ME]));
    pkg_link #(.W(RSP_W), .LAT(DIE_LAT)) u_as (.clk(clk), .rst_n(rst_n), .in_valid(tsv[CD]), .in(ts[CD]), .out_valid(crsv[ME]), .out(crs[ME]));
    genvar d, c;
    generate
        for (d = 0; d < 4; d++) begin : gen_absent
            // the two dies that are not there, and each die's own entry
            if (d != CD) begin : gen_a
                req_t q;
                rsp_t s;
                assign rqv[d] = 1'b0;
                assign rq[d]  = '0;
                assign q      = tq[d];
                assign s.dst  = q.src;
                assign s.line = '1;
                pkg_link #(.W(RSP_W), .LAT(DIE_LAT)) u_s (.clk(clk), .rst_n(rst_n), .in_valid(tqv[d]), .in(s), .out_valid(rsv[d]), .out(rs[d]));
            end
            if (d != ME) begin : gen_c
                req_t q;
                rsp_t s;
                assign crqv[d] = 1'b0;
                assign crq[d]  = '0;
                assign q       = ctq[d];
                assign s.dst   = q.src;
                assign s.line  = '1;
                pkg_link #(.W(RSP_W), .LAT(DIE_LAT)) u_s (.clk(clk), .rst_n(rst_n), .in_valid(ctqv[d]), .in(s), .out_valid(crsv[d]), .out(crs[d]));
            end
        end
    endgenerate

    logic [NCH-1:0][CAW-1:0] ar_addr;
    logic [NCH-1:0][ATW-1:0] aq_tag, as_tag;
    logic [63:0]             a_exit;
    logic [1:0]              a_stall;
    logic [63:0]             a_minst [2];
    logic                    a_rxr, p_ready;
    logic [63:0]             p_rdata;
    brians_chip #(.NUM_CORES(2), .GROUPS(GROUPS), .UNITS(UNITS), .DMA_CH(1), .LANES(4), .NCH(NCH), .RAM_BYTES(RAM_BYTES), .LINKED(1'b1)) u_arch (
        .clk(clk), .rst_n(rst_n),
        .hbm_req_valid(mem_req_valid[4]), .hbm_req_ready('1), .hbm_req_we(mem_req_we[4]), .hbm_req_addr(ar_addr),
        .hbm_req_wdata(mem_req_wdata[4]), .hbm_req_wmask(mem_req_wmask[4]), .hbm_req_tag(aq_tag),
        .hbm_rsp_valid(mem_rsp_valid[4]), .hbm_rsp_tag(as_tag), .hbm_rsp_rdata(mem_rsp_rdata[4]),
        .uart_tx_valid(uart_valid[2]), .uart_tx_data(uart_data[2]), .uart_rx_valid(1'b0), .uart_rx_data(8'd0), .uart_rx_ready(a_rxr),
        .exit_valid(exit_valid[2]), .exit_code(a_exit),
        .lk_req(iq), .lk_we(iw), .lk_line(il), .lk_addr(iaddr), .lk_wdata(iwd), .lk_wmask(iwm), .lk_wline(iwl), .lk_lmask(ilm), .lk_gnt(ig), .lk_rdata(ird), .lk_rline(irl),
        .eg_req(eq), .eg_we(ew), .eg_line(el), .eg_addr(eaddr), .eg_wdata(ewd), .eg_wmask(ewm), .eg_ack(ea), .eg_rline(erl),
        .pcie_lnk_req(1'b0), .pcie_lnk_we(1'b0), .pcie_lnk_addr('0), .pcie_lnk_wdata('0), .pcie_lnk_wmask('0),
        .pcie_lnk_ready(p_ready), .pcie_lnk_rdata(p_rdata), .pcie_lnk_up(1'b0),
        .core_stall(a_stall), .minstret(a_minst));
    assign exit_code[2] = a_exit[31:0];

    always_comb
        for (int k = 0; k < int'(NCH); k++) begin
            for (int m = 0; m < 4; m++) mem_req_addr[m][k] = 32'(p2_addr[m][k]);
            mem_req_addr[4][k] = 32'(ar_addr[k]);
            mem_req_tag[4][k]  = 8'(aq_tag[k]);
            as_tag[k]          = mem_rsp_tag[4][k][ATW-1:0];
            for (int m = 0; m < 2; m++) begin
                mem_req_tag[m][k]   = 8'(cq[m][k]);
                mem_req_tag[2+m][k] = 8'(gq[m][k]);
                cs[m][k]            = mem_rsp_tag[m][k][OTW-1:0];
                gs[m][k]            = mem_rsp_tag[2+m][k][GTW-1:0];
            end
        end
    wire unused_ok = &{1'b0, retired, a_exit[63:32], i2s, a_stall, a_minst[0], a_minst[1], a_rxr, tqv, tq, tsv, ts, mem_rsp_tag, ctqv, ctq, ctsv, cts, c_unused, c_a, c_d, c_m, c_w, c_r, c_b};
endmodule : two_packages
