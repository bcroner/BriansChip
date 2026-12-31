// BWGFGPU graphics die: one BWGFGPU (rtl/bwgf), its screen and sound outputs,
// this die's 32 GB of memory, and the links.
//
// GPU addresses may be local or global: a GPU can fetch assets from, and draw
// into, another die's memory. The screen should be in this die's own memory;
// only that is fast enough for one pixel per clock.
//
// Local map (reachable from other dies)
//   0x4000_0000  BWGFGPU registers (docs/PROGRAMMING.md in bcroner/BWGFGPU)
//   0x8000_0000  memory
module bwgf_die
    import pkg_link_pkg::*;
#(
    parameter logic [2:0]  SELF      = DIE_GFX0,
    parameter int unsigned NCH       = 8,
    parameter int unsigned LANES     = 8,
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,       // 32 GB
    localparam int unsigned M        = LANES + 3,
    localparam int unsigned TW       = $clog2(M),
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
    // screen and sound
    output logic                    scr_hsync,
    output logic                    scr_vsync,
    output logic                    scr_de,
    output logic [2:0][9:0]         scr_tmds,
    output logic [2:0]              i2s               // {data, left/right, bit clock}
);
    logic rn;
    reset_sync u_rst (.clk(clk), .rst_n_in(rst_n), .rst_n_out(rn));

    // ---------------- the GPU ----------------
    logic        mm_v, mm_we, rd_req, wr_req, irq, rd_valid;
    logic [11:0] mm_a;
    logic [31:0] mm_wd, mm_rd;
    logic [63:0] rd_addr, wr_addr, wr_data, s_addr, s_data;
    logic [7:0]  wr_strb;
    logic        s_flush, s_req, s_ready, s_valid;
    localparam int unsigned N = LANES + 2;
    logic [N-1:0]        r_req, r_we, r_line, r_gnt;
    logic [N-1:0][63:0]  r_addr, r_wdata;
    logic [N-1:0][7:0]   r_wmask;
    logic [N-1:0][511:0] r_rline;
    logic [N-1:0][63:0]  r_rdata;
    /* verilator lint_off PINCONNECTEMPTY */
    bwgfgpu_top u_gpu (
        .clk(clk), .rst_n(rn),
        .mmio_valid(mm_v), .mmio_we(mm_we), .mmio_addr(mm_a), .mmio_wdata(mm_wd), .mmio_rdata(mm_rd), .irq_out(irq),
        .dma_rd_req(rd_req), .dma_rd_addr(rd_addr), .dma_rd_valid(rd_valid), .dma_rd_data(r_rdata[0]),
        .fb_wr_req(wr_req), .fb_wr_addr(wr_addr), .fb_wr_data(wr_data), .fb_wr_strb(wr_strb), .fb_wr_ready(r_gnt[1]),
        .scan_flush(s_flush), .scan_rd_req(s_req), .scan_rd_addr(s_addr), .scan_rd_ready(s_ready), .scan_rd_valid(s_valid), .scan_rd_data(s_data),
        .hdmi_hsync(scr_hsync), .hdmi_vsync(scr_vsync), .hdmi_de(scr_de), .hdmi_vsync_irq(),
        .hdmi_tmds_ch0(scr_tmds[0]), .hdmi_tmds_ch1(scr_tmds[1]), .hdmi_tmds_ch2(scr_tmds[2]),
        .hdmi_aud_pkt_valid(), .hdmi_aud_pkt_data(), .i2s_bclk(i2s[0]), .i2s_lrclk(i2s[1]), .i2s_sdata(i2s[2]));
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------- requesters: 0 GPU reads, 1 GPU pixels, 2.. screen ----------------
    // GPU reads arrive as pulses, at most 8 open, and are answered in order
    logic        dq_v;
    logic [63:0] dq_a;
    pkg_fifo #(.W(64), .D(8)) u_dq (.clk(clk), .rst_n(rn), .push(rd_req), .in(rd_addr), .valid(dq_v), .out(dq_a), .pop(r_gnt[0]));
    assign rd_valid = r_req[0] && r_gnt[0];
    logic [LANES-1:0]       l_req;
    logic [LANES-1:0][63:0] l_addr;
    bwgf_stream #(.LANES(LANES)) u_stream (
        .clk(clk), .rst_n(rn), .flush(s_flush), .rd_req(s_req), .rd_addr(s_addr), .rd_ready(s_ready), .rd_valid(s_valid),
        .rd_data(s_data), .l_req(l_req), .l_addr(l_addr), .l_gnt(r_gnt[N-1:2]), .l_rline(r_rline[N-1:2]));
    always_comb begin
        r_req   = '0;
        r_we    = '0;
        r_line  = '1;
        r_addr  = '0;
        r_wdata = '0;
        r_wmask = '0;
        r_req[0]   = dq_v;
        r_line[0]  = 1'b0;
        r_addr[0]  = {dq_a[63:3], 3'd0};
        r_req[1]   = wr_req;
        r_we[1]    = 1'b1;
        r_line[1]  = 1'b0;
        r_addr[1]  = {wr_addr[63:3], 3'd0};
        r_wdata[1] = wr_data;
        r_wmask[1] = wr_strb;
        for (int i = 0; i < int'(LANES); i++) begin
            r_req[2+i]  = l_req[i];
            r_addr[2+i] = l_addr[i];
        end
    end

    // ---------------- local requests to the fabric, global ones to the links ----------------
    logic [M-1:0]        m_req, m_we, m_line, m_gnt;
    logic [M-1:0][63:0]  m_addr, m_wdata, m_rdata;
    logic [M-1:0][7:0]   m_wmask;
    logic [M-1:0][511:0] m_rline;
    logic                in_req, in_we, in_line;
    logic [63:0]         in_addr, in_wdata;
    logic [7:0]          in_wmask;
    logic [511:0]        in_wline;
    logic [63:0]         in_lmask;
    logic [M-1:0][511:0] m_wline;
    logic [M-1:0][63:0]  m_lmask;
    logic [N-1:0]        g_want;
    logic                eg_busy, eg_ack, eg_any;
    logic [TW-1:0]       eg_sel, eg_pick;
    logic [511:0]        eg_rline;
    always_comb begin
        eg_any  = 1'b0;
        eg_pick = '0;
        for (int i = int'(N) - 1; i >= 0; i--) begin
            g_want[i] = r_req[i] && is_global(r_addr[i]);
            if (g_want[i]) begin
                eg_any  = 1'b1;
                eg_pick = TW'(i);
            end
        end
        for (int i = 0; i < int'(N); i++) begin
            m_req[i]   = r_req[i] && !is_global(r_addr[i]);
            m_we[i]    = r_we[i];
            m_line[i]  = r_line[i];
            m_addr[i]  = r_addr[i];
            m_wdata[i] = r_wdata[i];
            m_wmask[i] = r_wmask[i];
            r_gnt[i]   = m_gnt[i] || (eg_ack && eg_sel == TW'(i));
            r_rline[i] = m_gnt[i] ? m_rline[i] : eg_rline;
            r_rdata[i] = m_gnt[i] ? m_rdata[i] : eg_rline[63:0];
        end
        m_req[N]   = in_req;                          // other dies
        m_we[N]    = in_we;
        m_line[N]  = in_line;
        m_addr[N]  = in_addr;
        m_wdata[N] = in_wdata;
        m_wmask[N] = in_wmask;
        m_wline    = '0;                              // only other dies write whole lines
        m_lmask    = '0;
        m_wline[N] = in_wline;
        m_lmask[N] = in_lmask;
    end
    always_ff @(posedge clk or negedge rn)
        if (!rn) begin
            eg_busy <= 1'b0;
            eg_sel  <= '0;
        end else if (eg_busy) begin
            if (eg_ack) eg_busy <= 1'b0;
        end else if (eg_any) begin
            eg_busy <= 1'b1;
            eg_sel  <= eg_pick;
        end

    pkg_port #(.SELF(SELF), .INGRESS_IO(1'b1), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_port (
        .clk(clk), .rst_n(rn),
        .tx_req_valid(tx_req_valid), .tx_req(tx_req), .rx_req_valid(rx_req_valid), .rx_req(rx_req),
        .tx_rsp_valid(tx_rsp_valid), .tx_rsp(tx_rsp), .rx_rsp_valid(rx_rsp_valid), .rx_rsp(rx_rsp),
        .eg_req(eg_busy), .eg_we(r_we[eg_sel]), .eg_line(r_line[eg_sel]), .eg_addr(r_addr[eg_sel]),
        .eg_wdata(r_wdata[eg_sel]), .eg_wmask(r_wmask[eg_sel]), .eg_wline('0), .eg_lmask('0), .eg_ack(eg_ack), .eg_rline(eg_rline),
        .in_req(in_req), .in_we(in_we), .in_line(in_line), .in_addr(in_addr), .in_wdata(in_wdata),
        .in_wmask(in_wmask), .in_wline(in_wline), .in_lmask(in_lmask), .in_gnt(m_gnt[N]), .in_rdata(m_rdata[N]), .in_rline(m_rline[N]));

    logic         io_req, io_we, io_line, io_ack, inval_v;
    logic [63:0]  io_addr, io_wdata, inval_a;
    logic [7:0]   io_wmask;
    chip_fabric #(.M(M), .NCH(NCH), .CAW(CAW), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_fabric (
        .clk(clk), .rst_n(rn),
        .m_req(m_req), .m_we(m_we), .m_line(m_line), .m_addr(m_addr), .m_wdata(m_wdata), .m_wmask(m_wmask),
        .m_wline(m_wline), .m_lmask(m_lmask), .m_gnt(m_gnt), .m_rdata(m_rdata), .m_rline(m_rline),
        .inval_valid(inval_v), .inval_addr(inval_a),
        .hbm_req_valid(mem_req_valid), .hbm_req_ready(mem_req_ready), .hbm_req_we(mem_req_we), .hbm_req_addr(mem_req_addr),
        .hbm_req_wdata(mem_req_wdata), .hbm_req_wmask(mem_req_wmask), .hbm_req_tag(mem_req_tag),
        .hbm_rsp_valid(mem_rsp_valid), .hbm_rsp_tag(mem_rsp_tag), .hbm_rsp_rdata(mem_rsp_rdata),
        .io_req(io_req), .io_we(io_we), .io_line(io_line), .io_addr(io_addr), .io_wdata(io_wdata), .io_wmask(io_wmask),
        .io_busy(1'b0), .io_ack(io_ack), .io_rdata(io_dword), .io_rline('0));

    // ---------------- registers ----------------
    // Registers are 32 bits. A write goes to the half its byte mask selects; a
    // read returns both halves of the doubleword, taken one after the other.
    logic        half;
    logic [31:0] lo_q;
    logic [63:0] io_dword;
    wire         sel = io_addr[63:12] == 52'h4_0000;
    wire         hi  = io_we ? !(|io_wmask[3:0]) : half;
    assign mm_v     = io_req && sel && !io_line;
    assign mm_we    = io_we;
    assign mm_a     = {io_addr[11:3], hi, 2'd0};
    assign mm_wd    = hi ? io_wdata[63:32] : io_wdata[31:0];
    assign io_ack   = io_req && (io_we || half);
    assign io_dword = sel ? {mm_rd, lo_q} : 64'd0;
    always_ff @(posedge clk or negedge rn)
        if (!rn)                   half <= 1'b0;
        else if (io_req && !io_we) half <= !half;
    always_ff @(posedge clk) if (!half) lo_q <= mm_rd;

    wire unused_ok = &{1'b0, irq, inval_v, inval_a, io_addr[2:0], dq_a[2:0], wr_addr[2:0], r_rline[1:0], r_rdata[N-1:1], io_wmask[7:4]};
endmodule : bwgf_die
