// BriansOmnibus CPU die: the four-core BriansOmnibus SoC (rtl/omnibus), this
// die's 32 GB of memory, and the links to the other dies.
//
// Local map: BriansOmnibus's own (omnibus_soc.sv), with memory at 0x8000_0000.
// A global address (pkg_link_pkg.sv) reaches another die; the cores do not
// cache those, so registers and mailboxes on other dies read true.
//
// Other dies can read and write this die's memory but not its devices. Their
// writes take turns with the cores' own memory accesses and drop the line from
// all four cores' caches before the cores go on, so memory here stays coherent.
//
// A copy engine (pkg_dma.sv) moves blocks between any two dies' memories.
module omnibus_die
    import pkg_link_pkg::*;
#(
    parameter logic [2:0]  SELF      = DIE_OMNI0,
    parameter int unsigned NCH       = 8,
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,       // 32 GB
    localparam int unsigned M        = 2,                     // 0 = cores and incoming writes, 1 = incoming reads
    localparam int unsigned TW       = 1,
    localparam int unsigned CAW      = $clog2(RAM_BYTES / 64'd64 / 64'(NCH))
)(
    input  logic                    clk,
    input  logic                    rst_n,
    output logic [4:0]              tx_req_valid,
    output logic [4:0][REQ_W-1:0]   tx_req,
    input  logic [4:0]              rx_req_valid,
    input  logic [4:0][REQ_W-1:0]   rx_req,
    output logic [4:0]              tx_rsp_valid,
    output logic [4:0][RSP_W-1:0]   tx_rsp,
    input  logic [4:0]              rx_rsp_valid,
    input  logic [4:0][RSP_W-1:0]   rx_rsp,
    output logic [NCH-1:0]          mem_req_valid,
    input  logic [NCH-1:0]          mem_req_ready,
    output logic [NCH-1:0]          mem_req_we,
    output logic [NCH-1:0][CAW-1:0] mem_req_addr,
    output logic [NCH-1:0][511:0]   mem_req_wdata,
    output logic [NCH-1:0][63:0]    mem_req_wmask,
    output logic [NCH-1:0][TW-1:0]  mem_req_tag,
    input  logic [NCH-1:0]          mem_rsp_valid,
    input  logic [NCH-1:0][TW-1:0]  mem_rsp_tag,
    input  logic [NCH-1:0][511:0]   mem_rsp_rdata,
    output logic                    uart_tx_valid,
    output logic [7:0]              uart_tx_data,
    output logic                    exit_valid,
    output logic [31:0]             exit_code,        // the finisher value: 0x5555 = pass
    output logic [3:0]              retired
);
    logic rn;
    reset_sync u_rst (.clk(clk), .rst_n_in(rst_n), .rst_n_out(rn));

    // ---------------- the SoC ----------------
    logic         c_req, c_we, c_ack, x_req, x_we, x_ack, inval;
    logic [63:0]  c_addr, x_addr, x_wdata, inval_addr;
    logic [255:0] c_wdata, c_rdata;
    logic [31:0]  c_wstrb;
    logic [7:0]   x_wstrb;
    logic [511:0] x_rline;
    logic         host_req;
    /* verilator lint_off PINCONNECTEMPTY */
    omnibus_soc #(.RAM_BYTES(RAM_BYTES), .PAW(48), .HART_BASE(SELF[0] ? 64'd4 : 64'd0)) u_soc (
        .clk(clk), .rst_n(rn),
        .mem_req(c_req), .mem_we(c_we), .mem_addr(c_addr), .mem_wdata(c_wdata), .mem_wstrb(c_wstrb), .mem_ack(c_ack), .mem_rdata(c_rdata),
        .ext_inval(inval), .ext_inval_addr(inval_addr),
        .ext_req(x_req), .ext_we(x_we), .ext_addr(x_addr), .ext_wdata(x_wdata), .ext_wstrb(x_wstrb), .ext_ack(x_ack), .ext_rdata(x_rline[63:0]),
        // BriansOmnibus's AppleSMC and VirtIO windows need a host-side responder: none here, they read 0
        .host_req(host_req), .host_we(), .mmio_applesmc_sel(), .mmio_virtio_sel(), .host_addr(), .host_wdata(),
        .host_ack(host_req), .host_rdata(64'd0),
        .uart_tx_valid(uart_tx_valid), .uart_tx_data(uart_tx_data), .uart_rx_valid(1'b0), .uart_rx_data(8'd0), .uart_rx_ready(),
        .finish_valid(exit_valid), .finish_code(exit_code),
        .smc_irq_pending(), .smc_fault_gpa(), .core_tso_en(), .snoop_invalidate_mask(),
        .commit_valid(retired), .commit_pc(), .commit_inst(), .commit_we(), .commit_rd(), .commit_data());
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------- links ----------------
    logic         pt_req, pt_we, pt_line, pt_gnt;                     // from the other dies
    logic [63:0]  pt_addr, pt_wdata, pt_lmask;
    logic [7:0]   pt_wmask;
    logic [511:0] pt_wline;
    logic         in_req, in_we, in_line, in_gnt;                     // the same, or this die's copy engine
    logic [63:0]  in_addr, in_wdata, in_lmask;
    logic [7:0]   in_wmask;
    logic [511:0] in_wline;
    logic [M-1:0]        m_req, m_we, m_line, m_gnt;
    logic [M-1:0][63:0]  m_addr, m_wdata, m_rdata, m_lmask;
    logic [M-1:0][7:0]   m_wmask;
    logic [M-1:0][511:0] m_rline, m_wline;
    logic         d_req, d_global, d_we, d_ack;                       // copy engine
    logic [63:0]  d_addr, d_lmask, r_rdata;
    logic [511:0] d_wline, eg_rline;
    logic         eg_busy, eg_dma, eg_ack, in_busy, in_own, in_dma;
    // a doubleword write; the link protocol returns at least the doubleword on a read
    pkg_port #(.SELF(SELF), .INGRESS_IO(1'b0), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_port (
        .clk(clk), .rst_n(rn),
        .tx_req_valid(tx_req_valid), .tx_req(tx_req), .rx_req_valid(rx_req_valid), .rx_req(rx_req),
        .tx_rsp_valid(tx_rsp_valid), .tx_rsp(tx_rsp), .rx_rsp_valid(rx_rsp_valid), .rx_rsp(rx_rsp),
        .eg_req(eg_busy), .eg_we(eg_dma ? d_we : x_we), .eg_line(eg_dma), .eg_addr(eg_dma ? d_addr : {x_addr[63:3], 3'd0}),
        .eg_wdata(x_wdata), .eg_wmask(x_wstrb), .eg_wline(d_wline), .eg_lmask(d_lmask), .eg_ack(eg_ack), .eg_rline(eg_rline),
        .in_req(pt_req), .in_we(pt_we), .in_line(pt_line), .in_addr(pt_addr), .in_wdata(pt_wdata), .in_wmask(pt_wmask),
        .in_wline(pt_wline), .in_lmask(pt_lmask), .in_gnt(pt_gnt), .in_rdata(m_rdata[1]), .in_rline(m_rline[1]));

    // ---------------- copy engine; it shares the links with the cores, and the memory with the other dies ----------------
    wire          x_dma  = x_addr[46:44] == SELF && x_addr[43:42] == SPACE_REG;       // its registers
    wire          x_out  = x_req && !x_dma;
    wire          d_out  = d_req && d_global;
    wire          d_here = d_req && !d_global;
    pkg_dma #(.RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_dma (
        .clk(clk), .rst_n(rn), .r_req(x_req && x_dma), .r_we(x_we), .r_addr(x_addr[4:3]), .r_wdata(x_wdata), .r_rdata(r_rdata),
        .d_req(d_req), .d_global(d_global), .d_we(d_we), .d_addr(d_addr), .d_wline(d_wline), .d_lmask(d_lmask), .d_ack(d_ack),
        .d_rline(d_global ? eg_rline : m_rline[1]));
    assign x_ack   = x_dma ? x_req : (eg_ack && !eg_dma);
    assign x_rline = x_dma ? {448'd0, r_rdata} : eg_rline;
    assign d_ack   = d_global ? (eg_ack && eg_dma) : (in_gnt && in_dma);
    assign pt_gnt  = in_gnt && !in_dma;
    always_ff @(posedge clk or negedge rn)
        if (!rn) begin
            eg_busy <= 1'b0; eg_dma <= 1'b0; in_busy <= 1'b0; in_own <= 1'b0;
        end else begin
            if (eg_busy) begin
                if (eg_ack) eg_busy <= 1'b0;
            end else if (x_out || d_out) begin
                eg_busy <= 1'b1;
                eg_dma  <= d_out && (!x_out || !eg_dma);                // take turns
            end
            in_busy <= in_req && !in_gnt;
            in_own  <= in_dma;
        end
    assign in_dma   = in_busy ? in_own : (d_here && (!pt_req || !in_own));
    assign in_req   = in_dma ? d_here : pt_req;
    assign in_we    = in_dma ? d_we   : pt_we;
    assign in_line  = in_dma || pt_line;
    assign in_addr  = in_dma ? d_addr  : pt_addr;
    assign in_wdata = pt_wdata;
    assign in_wmask = pt_wmask;
    assign in_wline = in_dma ? d_wline : pt_wline;
    assign in_lmask = in_dma ? d_lmask : pt_lmask;

    // ---------------- one RAM access at a time for the cores and incoming writes ----------------
    typedef enum logic [2:0] {FREE, CORE, INWR, INVAL, INVAL2} own_t;
    own_t own;
    always_ff @(posedge clk or negedge rn)
        if (!rn) own <= FREE;
        else
            case (own)
                FREE:  if (in_req && in_we) own <= INWR; else if (c_req) own <= CORE;
                CORE:  if (m_gnt[0]) own <= FREE;
                INWR:  if (m_gnt[0]) own <= INVAL;
                INVAL: own <= inval_line ? INVAL2 : FREE;             // the cores' lines are 32 bytes
                default: own <= FREE;
            endcase
    logic inval_line;
    always_ff @(posedge clk)
        if (own == INWR) begin
            inval_addr <= {in_addr[63:6], in_addr[5] && !in_line, 5'd0};
            inval_line <= in_line;
        end else if (own == INVAL) inval_addr[5] <= 1'b1;
    assign inval   = own == INVAL || own == INVAL2;
    assign c_ack   = own == CORE && m_gnt[0];
    assign c_rdata = c_addr[5] ? m_rline[0][511:256] : m_rline[0][255:0];
    assign in_gnt  = in_we ? (own == INWR && m_gnt[0]) : m_gnt[1];
    always_comb begin
        m_req   = '0;
        m_we    = '0;
        m_line  = '1;
        m_addr  = '0;
        m_wdata = '0;
        m_wmask = '0;
        m_wline = '0;
        m_lmask = '0;
        if (own == INWR) begin
            m_req[0]   = 1'b1;
            m_we[0]    = 1'b1;
            m_line[0]  = in_line;
            m_addr[0]  = {in_addr[63:3], 3'd0};
            m_wline[0] = in_wline;
            m_lmask[0] = in_lmask;
            m_wdata[0] = in_wdata;
            m_wmask[0] = in_wmask;
        end else begin
            m_req[0]   = own == CORE;
            m_we[0]    = c_we;
            m_addr[0]  = {c_addr[63:6], 6'd0};
            m_wline[0] = {2{c_wdata}};
            m_lmask[0] = c_addr[5] ? {c_wstrb, 32'd0} : {32'd0, c_wstrb};
        end
        m_req[1]  = in_req && !in_we;
        m_line[1] = in_line;
        m_addr[1] = in_addr;
    end

    logic         io_req, io_we, io_line, fi_v;
    logic [63:0]  io_addr, io_wdata, fi_a;
    logic [7:0]   io_wmask;
    chip_fabric #(.M(M), .NCH(NCH), .CAW(CAW), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_fabric (
        .clk(clk), .rst_n(rn),
        .m_req(m_req), .m_we(m_we), .m_line(m_line), .m_addr(m_addr), .m_wdata(m_wdata), .m_wmask(m_wmask),
        .m_wline(m_wline), .m_lmask(m_lmask), .m_gnt(m_gnt), .m_rdata(m_rdata), .m_rline(m_rline),
        .inval_valid(fi_v), .inval_addr(fi_a),
        .hbm_req_valid(mem_req_valid), .hbm_req_ready(mem_req_ready), .hbm_req_we(mem_req_we), .hbm_req_addr(mem_req_addr),
        .hbm_req_wdata(mem_req_wdata), .hbm_req_wmask(mem_req_wmask), .hbm_req_tag(mem_req_tag),
        .hbm_rsp_valid(mem_rsp_valid), .hbm_rsp_tag(mem_rsp_tag), .hbm_rsp_rdata(mem_rsp_rdata),
        // only memory is ever addressed here
        .io_req(io_req), .io_we(io_we), .io_line(io_line), .io_addr(io_addr), .io_wdata(io_wdata), .io_wmask(io_wmask),
        .io_busy(1'b0), .io_ack(io_req), .io_rdata(64'd0), .io_rline('0));

    wire unused_ok = &{1'b0, io_we, io_line, io_addr, io_wdata, io_wmask, fi_v, fi_a, m_rdata[0], x_rline[511:64],
                       x_addr[2:0], c_addr[4:0]};
endmodule : omnibus_die
