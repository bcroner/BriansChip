// BriansChip on-chip fabric.
//
// Masters: port 0 is the CPU cluster; the others are DMA lanes. Each master
// port uses the tile bus protocol (hold the request until gnt; read data in
// the gnt cycle) and has at most one transaction in flight, so many masters
// together keep many memory requests in flight.
//   we=0 line=0  read the doubleword at addr       -> rdata
//   we=0 line=1  read the 64-byte line at addr     -> rline
//   we=1 line=0  write wdata under byte mask wmask (8 bytes at addr)
//   we=1 line=1  write wline under byte mask lmask (64 bytes at addr)
//
// Slaves:
//   HBM: addresses RAM_BASE .. RAM_BASE+RAM_BYTES, interleaved by 64-byte
//        line over NCH pseudo-channel ports (line % NCH). Each port has a
//        request queue; writes are posted (granted when queued), reads are
//        granted when the channel returns the line. A channel answers its
//        requests in order, so a read after a write to the same line sees it.
//   MMIO: everything else, one request at a time (chip_periph).
//
// One request is accepted per cycle (round robin among masters whose target
// can take it). A line or word written by a DMA lane is reported to the CPU
// cluster as a line invalidation when it is queued; the cluster snoops its
// own writes.
module chip_fabric #(
    parameter int unsigned M         = 5,          // master ports (0 = CPU)
    parameter int unsigned NCH       = 4,          // HBM pseudo-channels (power of 2)
    parameter int unsigned QD        = 8,          // queue depth per channel
    parameter int unsigned CAW       = 32,         // channel line-address width
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,
    parameter int unsigned TW        = (M > 1) ? $clog2(M) : 1   // request tag width (may leave room for other tags)
)(
    input  logic                  clk,
    input  logic                  rst_n,
    // master ports
    input  logic [M-1:0]          m_req,
    input  logic [M-1:0]          m_we,
    input  logic [M-1:0]          m_line,
    input  logic [M-1:0][63:0]    m_addr,
    input  logic [M-1:0][63:0]    m_wdata,
    input  logic [M-1:0][7:0]     m_wmask,
    input  logic [M-1:0][511:0]   m_wline,
    input  logic [M-1:0][63:0]    m_lmask,
    output logic [M-1:0]          m_gnt,
    output logic [M-1:0][63:0]    m_rdata,
    output logic [M-1:0][511:0]   m_rline,
    // CPU cluster: lines written by DMA
    output logic                  inval_valid,
    output logic [63:0]           inval_addr,
    // HBM pseudo-channel ports (to the HBM controller / PHY IP)
    output logic [NCH-1:0]        hbm_req_valid,
    input  logic [NCH-1:0]        hbm_req_ready,
    output logic [NCH-1:0]        hbm_req_we,
    output logic [NCH-1:0][CAW-1:0] hbm_req_addr,  // line address within the channel
    output logic [NCH-1:0][511:0] hbm_req_wdata,
    output logic [NCH-1:0][63:0]  hbm_req_wmask,
    output logic [NCH-1:0][TW-1:0] hbm_req_tag,
    input  logic [NCH-1:0]        hbm_rsp_valid,
    input  logic [NCH-1:0][TW-1:0] hbm_rsp_tag,
    input  logic [NCH-1:0][511:0] hbm_rsp_rdata,
    // MMIO slave (chip_periph)
    output logic                  io_req,
    output logic                  io_we,
    output logic                  io_line,
    output logic [63:0]           io_addr,
    output logic [63:0]           io_wdata,
    output logic [7:0]            io_wmask,
    input  logic                  io_busy,          // cannot take a request this cycle
    input  logic                  io_ack,           // the request taken earlier is done
    input  logic [63:0]           io_rdata,
    input  logic [511:0]          io_rline
);
    localparam int unsigned CB = (NCH > 1) ? $clog2(NCH) : 1;
    localparam int unsigned MW = (M > 1) ? $clog2(M) : 1;           // a master's number; tags may be wider

    function automatic logic is_hbm(input logic [63:0] a);
        return a >= RAM_BASE && a < RAM_BASE + RAM_BYTES;
    endfunction

    // ---------------- per-channel request queues ----------------
    logic [NCH-1:0] q_full, q_push;

    // the accepted request, formatted for a channel
    logic          a_we;
    logic [CAW-1:0] a_caddr;
    logic [511:0]  a_data;
    logic [63:0]   a_mask;
    logic [TW-1:0] a_tag;

    genvar gc;
    generate
        for (gc = 0; gc < NCH; gc++) begin : gen_q
            hbm_queue #(.QD(QD), .CAW(CAW), .TW(TW)) u_q (
                .clk(clk), .rst_n(rst_n),
                .push(q_push[gc]), .full(q_full[gc]),
                .in_we(a_we), .in_addr(a_caddr), .in_data(a_data), .in_mask(a_mask), .in_tag(a_tag),
                .valid(hbm_req_valid[gc]), .ready(hbm_req_ready[gc]), .out_we(hbm_req_we[gc]),
                .out_addr(hbm_req_addr[gc]), .out_data(hbm_req_wdata[gc]), .out_mask(hbm_req_wmask[gc]),
                .out_tag(hbm_req_tag[gc])
            );
        end
    endgenerate

    // ---------------- request arbitration ----------------
    logic [M-1:0]        inflight;          // a read or an MMIO access waits for its answer
    logic [M-1:0][2:0]   wsel;              // doubleword of a word read
    logic [MW-1:0]       rr;
    logic [M-1:0]        elig;
    logic [M-1:0][CB-1:0] tgt_ch;
    logic [M-1:0]        tgt_hbm;

    /* verilator lint_off UNUSEDSIGNAL */   // only the channel bits of the offset
    always_comb
        for (int m = 0; m < int'(M); m++) begin
            logic [63:0] off;
            off        = m_addr[m] - RAM_BASE;
            tgt_hbm[m] = is_hbm(m_addr[m]);
            tgt_ch[m]  = off[6 +: CB];
            elig[m]    = m_req[m] && !inflight[m] &&
                         (tgt_hbm[m] ? !q_full[tgt_ch[m]] : (!io_busy && !io_req_r));
        end
    /* verilator lint_on UNUSEDSIGNAL */

    logic          sel_any;
    logic [MW-1:0] sel;
    always_comb begin
        sel_any = 1'b0;
        sel     = rr;
        for (int i = int'(M) - 1; i >= 0; i--)
            if (elig[MW'((32'(rr) + 32'(i)) % M)]) begin
                sel_any = 1'b1;
                sel     = MW'((32'(rr) + 32'(i)) % M);
            end
    end

    logic [NCH-1:0][MW-1:0] r_tag;           // answers come back only for this fabric's own tags
    always_comb for (int c = 0; c < int'(NCH); c++) r_tag[c] = MW'(hbm_rsp_tag[c]);

    // format the selected request
    always_comb begin
        logic [63:0] off;
        off     = m_addr[sel] - RAM_BASE;
        a_we    = m_we[sel];
        a_caddr = CAW'(off >> (6 + CB));
        a_tag   = TW'(sel);
        if (m_line[sel]) begin
            a_data = m_wline[sel];
            a_mask = m_lmask[sel];
        end else begin
            a_data = {8{m_wdata[sel]}};
            a_mask = 64'(m_wmask[sel]) << (8 * 32'(m_addr[sel][5:3]));
        end
        q_push = '0;
        if (sel_any && tgt_hbm[sel]) q_push[tgt_ch[sel]] = 1'b1;
    end

    // the MMIO request (registered; chip_periph answers with io_ack)
    logic          io_req_r;
    logic [MW-1:0] io_tag;
    assign io_req = io_req_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr       <= '0;
            inflight <= '0;
            wsel     <= '0;
            io_req_r <= 1'b0;
            io_tag   <= '0;
            io_we    <= 1'b0;
            io_line  <= 1'b0;
            io_addr  <= '0;
            io_wdata <= '0;
            io_wmask <= '0;
        end else begin
            // answers
            for (int c = 0; c < int'(NCH); c++)
                if (hbm_rsp_valid[c]) inflight[r_tag[c]] <= 1'b0;
            if (io_ack) begin
                inflight[io_tag] <= 1'b0;
                io_req_r         <= 1'b0;
            end
            // the accepted request
            if (sel_any) begin
                rr <= MW'((32'(sel) + 1) % M);
                if (!tgt_hbm[sel]) begin
                    inflight[sel] <= 1'b1;
                    io_req_r <= 1'b1;
                    io_tag   <= sel;
                    io_we    <= m_we[sel];
                    io_line  <= m_line[sel];
                    io_addr  <= m_addr[sel];
                    io_wdata <= m_wdata[sel];
                    io_wmask <= m_wmask[sel];
                end else if (!m_we[sel]) begin
                    inflight[sel] <= 1'b1;
                    wsel[sel]     <= m_addr[sel][5:3];
                end
            end
        end
    end

    // ---------------- grants and read data ----------------
    always_comb begin
        for (int m = 0; m < int'(M); m++) begin
            m_gnt[m]   = 1'b0;
            m_rline[m] = io_rline;
            m_rdata[m] = io_rdata;
        end
        // posted HBM writes are granted when queued
        if (sel_any && tgt_hbm[sel] && m_we[sel]) m_gnt[sel] = 1'b1;
        if (io_ack) m_gnt[io_tag] = 1'b1;
        for (int c = 0; c < int'(NCH); c++)
            if (hbm_rsp_valid[c]) begin
                m_gnt[r_tag[c]]   = 1'b1;
                m_rline[r_tag[c]] = hbm_rsp_rdata[c];
                m_rdata[r_tag[c]] = hbm_rsp_rdata[c][64 * 32'(wsel[r_tag[c]]) +: 64];
            end
    end

    // DMA writes to HBM invalidate the CPU's copies of the line
    assign inval_valid = sel_any && tgt_hbm[sel] && m_we[sel] && sel != '0;
    assign inval_addr  = {m_addr[sel][63:6], 6'd0};
endmodule : chip_fabric

