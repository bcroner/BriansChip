// The second package: BriansOmnibus 0 and 1 on one side, BWGFGPU 0 and 1 on
// the other, 32 GB of memory each, every die linked to the other three.
// The package-to-package link is on BriansOmnibus 0. Only the two BWGFGPU
// dies have screen outputs.
//
// Memory ports: index = die within the package (0, 1 = BriansOmnibus,
// 2, 3 = BWGFGPU), NCH channels each.
module package2
    import pkg_link_pkg::*;
#(
    parameter int unsigned NCH       = 8,
    parameter int unsigned LANES     = 8,            // screen read-ahead requests per GPU die
    parameter int unsigned DIE_LAT   = 4,            // cycles per die-to-die link
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,
    localparam int unsigned OTW      = 1,
    localparam int unsigned GTW      = $clog2(LANES + 3),
    localparam int unsigned CAW      = $clog2(RAM_BYTES / 64'd64 / 64'(NCH))
)(
    input  logic                             clk,
    input  logic                             rst_n,
    // package-to-package link
    output logic                             x_tx_req_valid,
    output logic [REQ_W-1:0]                 x_tx_req,
    input  logic                             x_rx_req_valid,
    input  logic [REQ_W-1:0]                 x_rx_req,
    output logic                             x_tx_rsp_valid,
    output logic [RSP_W-1:0]                 x_tx_rsp,
    input  logic                             x_rx_rsp_valid,
    input  logic [RSP_W-1:0]                 x_rx_rsp,
    // memory
    output logic [3:0][NCH-1:0]              mem_req_valid,
    input  logic [3:0][NCH-1:0]              mem_req_ready,
    output logic [3:0][NCH-1:0]              mem_req_we,
    output logic [3:0][NCH-1:0][CAW-1:0]     mem_req_addr,
    output logic [3:0][NCH-1:0][511:0]       mem_req_wdata,
    output logic [3:0][NCH-1:0][63:0]        mem_req_wmask,
    output logic [1:0][NCH-1:0][OTW-1:0]     cpu_req_tag,
    output logic [1:0][NCH-1:0][GTW-1:0]     gpu_req_tag,
    input  logic [3:0][NCH-1:0]              mem_rsp_valid,
    input  logic [1:0][NCH-1:0][OTW-1:0]     cpu_rsp_tag,
    input  logic [1:0][NCH-1:0][GTW-1:0]     gpu_rsp_tag,
    input  logic [3:0][NCH-1:0][511:0]       mem_rsp_rdata,
    // screens and sound
    output logic [1:0]                       scr_hsync,
    output logic [1:0]                       scr_vsync,
    output logic [1:0]                       scr_de,
    output logic [1:0][2:0][9:0]             scr_tmds,
    output logic [1:0][2:0]                  i2s,
    // bring-up
    output logic [1:0]                       uart_tx_valid,
    output logic [1:0][7:0]                  uart_tx_data,
    output logic [1:0]                       exit_valid,
    output logic [1:0][31:0]                 exit_code,
    output logic [1:0][3:0]                  retired
);
    logic [3:0][4:0]            tqv, rqv, tsv, rsv;
    logic [3:0][4:0][REQ_W-1:0] tq, rq;
    logic [3:0][4:0][RSP_W-1:0] ts, rs;

    // links between every pair of dies
    genvar a, b;
    generate
        for (a = 0; a < 4; a++) begin : gen_a
            for (b = 0; b < 4; b++) begin : gen_b
                if (a != b) begin : gen_l
                    pkg_link #(.W(REQ_W), .LAT(DIE_LAT)) u_q (.clk(clk), .rst_n(rst_n), .in_valid(tqv[a][b]), .in(tq[a][b]),
                                                              .out_valid(rqv[b][a]), .out(rq[b][a]));
                    pkg_link #(.W(RSP_W), .LAT(DIE_LAT)) u_s (.clk(clk), .rst_n(rst_n), .in_valid(tsv[a][b]), .in(ts[a][b]),
                                                              .out_valid(rsv[b][a]), .out(rs[b][a]));
                end else begin : gen_self
                    assign rqv[a][a] = 1'b0;
                    assign rq[a][a]  = '0;
                    assign rsv[a][a] = 1'b0;
                    assign rs[a][a]  = '0;
                end
            end
            if (a == 32'(GATEWAY2[1:0])) begin : gen_x
                assign rqv[a][4] = x_rx_req_valid;
                assign rq[a][4]  = x_rx_req;
                assign rsv[a][4] = x_rx_rsp_valid;
                assign rs[a][4]  = x_rx_rsp;
            end else begin : gen_nox
                assign rqv[a][4] = 1'b0;
                assign rq[a][4]  = '0;
                assign rsv[a][4] = 1'b0;
                assign rs[a][4]  = '0;
            end
        end
        for (a = 0; a < 2; a++) begin : gen_die
            omnibus_die #(.SELF(3'(4 + a)), .NCH(NCH), .RAM_BYTES(RAM_BYTES)) u_cpu (
                .clk(clk), .rst_n(rst_n),
                .tx_req_valid(tqv[a]), .tx_req(tq[a]), .rx_req_valid(rqv[a]), .rx_req(rq[a]),
                .tx_rsp_valid(tsv[a]), .tx_rsp(ts[a]), .rx_rsp_valid(rsv[a]), .rx_rsp(rs[a]),
                .mem_req_valid(mem_req_valid[a]), .mem_req_ready(mem_req_ready[a]), .mem_req_we(mem_req_we[a]),
                .mem_req_addr(mem_req_addr[a]), .mem_req_wdata(mem_req_wdata[a]), .mem_req_wmask(mem_req_wmask[a]),
                .mem_req_tag(cpu_req_tag[a]), .mem_rsp_valid(mem_rsp_valid[a]), .mem_rsp_tag(cpu_rsp_tag[a]),
                .mem_rsp_rdata(mem_rsp_rdata[a]),
                .uart_tx_valid(uart_tx_valid[a]), .uart_tx_data(uart_tx_data[a]), .exit_valid(exit_valid[a]),
                .exit_code(exit_code[a]), .retired(retired[a]));
            bwgf_die #(.SELF(3'(6 + a)), .NCH(NCH), .LANES(LANES), .RAM_BYTES(RAM_BYTES)) u_gfx (
                .clk(clk), .rst_n(rst_n),
                .tx_req_valid(tqv[2+a]), .tx_req(tq[2+a]), .rx_req_valid(rqv[2+a]), .rx_req(rq[2+a]),
                .tx_rsp_valid(tsv[2+a]), .tx_rsp(ts[2+a]), .rx_rsp_valid(rsv[2+a]), .rx_rsp(rs[2+a]),
                .mem_req_valid(mem_req_valid[2+a]), .mem_req_ready(mem_req_ready[2+a]), .mem_req_we(mem_req_we[2+a]),
                .mem_req_addr(mem_req_addr[2+a]), .mem_req_wdata(mem_req_wdata[2+a]), .mem_req_wmask(mem_req_wmask[2+a]),
                .mem_req_tag(gpu_req_tag[a]), .mem_rsp_valid(mem_rsp_valid[2+a]), .mem_rsp_tag(gpu_rsp_tag[a]),
                .mem_rsp_rdata(mem_rsp_rdata[2+a]),
                .scr_hsync(scr_hsync[a]), .scr_vsync(scr_vsync[a]), .scr_de(scr_de[a]), .scr_tmds(scr_tmds[a]), .i2s(i2s[a]));
        end
    endgenerate
    assign x_tx_req_valid = tqv[GATEWAY2[1:0]][4];
    assign x_tx_req       = tq[GATEWAY2[1:0]][4];
    assign x_tx_rsp_valid = tsv[GATEWAY2[1:0]][4];
    assign x_tx_rsp       = ts[GATEWAY2[1:0]][4];

    wire unused_ok = &{1'b0, tqv, tq, tsv, ts};
endmodule : package2
