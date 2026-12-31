// A die's connection to the other dies: both routers, and the conversion to
// and from the tile bus protocol of chip_fabric.sv.
//
//   eg_*  requests this die makes to a global address (hold until eg_ack)
//   in_*  requests other dies make here, as a chip_fabric master port
//
// INGRESS_IO = 0 lets other dies reach only this die's memory; other
// addresses read 0. Dies whose own masters share chip_fabric's one-at-a-time
// device port with their outgoing requests need this, so that two such dies
// can never wait for each other.
module pkg_port
    import pkg_link_pkg::*;
#(
    parameter logic [2:0]  SELF       = 3'd0,
    parameter bit          INGRESS_IO = 1'b0,
    parameter logic [63:0] RAM_BASE   = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES  = 64'h8_0000_0000
)(
    input  logic                   clk,
    input  logic                   rst_n,
    // to and from the peers' links (index = die within the package, 4 = other package)
    output logic [4:0]             tx_req_valid,
    output logic [4:0][REQ_W-1:0]  tx_req,
    input  logic [4:0]             rx_req_valid,
    input  logic [4:0][REQ_W-1:0]  rx_req,
    output logic [4:0]             tx_rsp_valid,
    output logic [4:0][RSP_W-1:0]  tx_rsp,
    input  logic [4:0]             rx_rsp_valid,
    input  logic [4:0][RSP_W-1:0]  rx_rsp,
    // outgoing
    input  logic                   eg_req,
    input  logic                   eg_we,
    input  logic                   eg_line,
    input  logic [63:0]            eg_addr,
    input  logic [63:0]            eg_wdata,
    input  logic [7:0]             eg_wmask,
    input  logic [511:0]           eg_wline,        // line writes
    input  logic [63:0]            eg_lmask,
    output logic                   eg_ack,
    output logic [511:0]           eg_rline,
    // incoming, as a fabric master
    output logic                   in_req,
    output logic                   in_we,
    output logic                   in_line,
    output logic [63:0]            in_addr,
    output logic [63:0]            in_wdata,
    output logic [7:0]             in_wmask,
    output logic [511:0]           in_wline,
    output logic [63:0]            in_lmask,
    input  logic                   in_gnt,
    input  logic [63:0]            in_rdata,
    input  logic [511:0]           in_rline
);
    localparam int unsigned ME = 32'(SELF[1:0]);

    // ---------------- outgoing requests ----------------
    logic sent;
    req_t eq;
    always_comb begin
        eq.we    = eg_we;
        eq.line  = eg_line;
        eq.addr  = eg_addr[43:0];
        eq.wdata = eg_line ? eg_wline : {448'd0, eg_wdata};
        eq.wmask = eg_line ? eg_lmask : {56'd0, eg_wmask};
        eq.src   = SELF;
        eq.dst   = eg_addr[46:44];
    end
    wire launch = eg_req && !sent;
    logic l_rsp_valid;
    rsp_t l_rsp;
    assign eg_ack   = sent && l_rsp_valid;
    assign eg_rline = l_rsp.line;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)      sent <= 1'b0;
        else if (eg_ack) sent <= 1'b0;
        else if (launch) sent <= 1'b1;

    // ---------------- incoming requests ----------------
    logic l_req_valid, q_valid, q_pop;
    logic [REQ_W-1:0] l_req_bits;
    req_t q;
    pkg_fifo #(.W(REQ_W), .D(QDEPTH)) u_in (.clk(clk), .rst_n(rst_n), .push(l_req_valid), .in(l_req_bits),
                                            .valid(q_valid), .out(q), .pop(q_pop));
    wire [63:0] q_addr = {20'd0, q.addr};
    wire        q_ram  = q_addr >= RAM_BASE && q_addr < RAM_BASE + RAM_BYTES;
    wire        q_deny = q_valid && !q_ram && !INGRESS_IO;
    assign in_req   = q_valid && !q_deny;
    assign in_we    = q.we;
    assign in_line  = q.line;
    assign in_addr  = q_addr;
    assign in_wdata = q.wdata[63:0];
    assign in_wmask = q.wmask[7:0];
    assign in_wline = q.wdata;
    assign in_lmask = q.wmask;
    assign q_pop    = q_deny || (in_req && in_gnt);
    rsp_t ar;
    always_comb begin
        ar.dst  = q.src;
        ar.line = q_deny ? '0 : q.line ? in_rline : {448'd0, in_rdata};
    end

    // ---------------- routers ----------------
    logic [4:0]            rq_iv, rq_ov, rs_iv, rs_ov;
    logic [4:0][REQ_W-1:0] rq_i, rq_o;
    logic [4:0][RSP_W-1:0] rs_i, rs_o;
    always_comb begin
        rq_iv = rx_req_valid;  rq_i = rx_req;
        rs_iv = rx_rsp_valid;  rs_i = rx_rsp;
        rq_iv[ME] = launch;    rq_i[ME] = eq;
        rs_iv[ME] = q_pop;     rs_i[ME] = ar;
        tx_req_valid = rq_ov;  tx_req = rq_o;
        tx_rsp_valid = rs_ov;  tx_rsp = rs_o;
        tx_req_valid[ME] = 1'b0;
        tx_rsp_valid[ME] = 1'b0;
    end
    assign l_req_valid = rq_ov[ME];
    assign l_req_bits  = rq_o[ME];
    assign l_rsp_valid = rs_ov[ME];
    assign l_rsp       = rs_o[ME];
    pkg_router #(.W(REQ_W), .SELF(SELF)) u_rq (.clk(clk), .rst_n(rst_n), .in_valid(rq_iv), .in(rq_i), .out_valid(rq_ov), .out(rq_o));
    pkg_router #(.W(RSP_W), .SELF(SELF)) u_rs (.clk(clk), .rst_n(rst_n), .in_valid(rs_iv), .in(rs_i), .out_valid(rs_ov), .out(rs_o));

    wire unused_ok = &{1'b0, eg_addr[63:47], l_rsp.dst, q.dst};
endmodule : pkg_port
