// BriansChip: a BriansRISCV CPU cluster and BriansArch NAND groups on one die,
// with HBM.
//
//   CPU      NUM_CORES BriansRISCV cores (10-wide out-of-order RV64GC), each
//            with a 32 KB L1I and an 8 KB L1D (cpu_cluster.sv)
//   GPU      GROUPS BriansArch groups of UNITS hierarchical 256-NAND units
//            (256 x 256 x 256 = 16.8 million NAND gates at full size), each
//            group with its own clock gate and reset (nand_group.sv)
//   GPU ctrl registers, per-group windows, DMA_CH DMA channels of LANES
//            lanes each, done interrupts (gpu_ctrl.sv, gpu_dma.sv)
//   3SAT     BriansBonerCores accelerator; its clause streamer and search
//            engine share HBM channel NCH-1 with the fabric (hbm_share.sv)
//   Fabric   CPU port + DMA lanes to NCH HBM pseudo-channel ports and the MMIO
//            devices (chip_fabric.sv)
//   PCIe EP  the endpoint of a BriansSupercompute board's PCIe link: the host
//            reads and writes this chip's memory through the endpoint's BAR as
//            a fabric master, and the two share a mailbox (pcie_ep.sv)
//   Devices  boot ROM, CLINT, UART, test status (chip_periph.sv)
//
// Boot: every hart starts in the boot ROM at 0x1000 and jumps to RAM_BASE,
// where software (loaded into HBM by the boot flow or the testbench) runs.
// The HBM ports connect to the HBM controller and PHY IP of the target
// process (one port per pseudo-channel); see README.md.
module brians_chip
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NUM_CORES = 4,
    parameter int unsigned GROUPS    = 256,
    parameter int unsigned UNITS     = 256,
    parameter int unsigned DMA_CH    = 16,
    parameter int unsigned LANES     = 4,
    parameter int unsigned NCH       = 128,                  // 4 HBM3 stacks x 32 pseudo-channels
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000,       // 32 GB: 4 stacks of 8 GB
    parameter bit          LINKED    = 1'b0,                  // 1 = other dies are attached
    parameter logic [63:0] GPU_REGS  = 64'h2000_0000,
    parameter logic [63:0] GPU_WIN   = 64'h100_0000_0000,
    parameter logic [63:0] PCIE_BAR_BYTES = 64'h1000_0000,    // the PCIe BAR: 256 MB of this chip's memory
    localparam int unsigned GM       = DMA_CH * LANES,        // fabric masters: 0 the CPU, 1 the PCIe endpoint, 2..GM+1 the DMA lanes,
    localparam int unsigned M        = GM + 3,                // and the last is the links to other dies
    localparam int unsigned TW       = $clog2(M + 2),         // the masters and the 3SAT accelerator's two readers
    localparam int unsigned CAW      = $clog2(RAM_BYTES / 64'd64 / 64'(NCH))
)(
    input  logic                    clk,
    input  logic                    rst_n,          // asynchronous, active low
    // HBM pseudo-channel ports
    output logic [NCH-1:0]          hbm_req_valid,
    input  logic [NCH-1:0]          hbm_req_ready,
    output logic [NCH-1:0]          hbm_req_we,
    output logic [NCH-1:0][CAW-1:0] hbm_req_addr,
    output logic [NCH-1:0][511:0]   hbm_req_wdata,
    output logic [NCH-1:0][63:0]    hbm_req_wmask,
    output logic [NCH-1:0][TW-1:0]  hbm_req_tag,
    input  logic [NCH-1:0]          hbm_rsp_valid,
    input  logic [NCH-1:0][TW-1:0]  hbm_rsp_tag,
    input  logic [NCH-1:0][511:0]   hbm_rsp_rdata,
    // PCIe endpoint link (to the board's root complex, one doubleword at a time)
    input  logic                    pcie_lnk_req,
    input  logic                    pcie_lnk_we,
    input  logic [31:0]             pcie_lnk_addr,
    input  logic [63:0]             pcie_lnk_wdata,
    input  logic [7:0]              pcie_lnk_wmask,
    output logic                    pcie_lnk_ready,
    output logic [63:0]             pcie_lnk_rdata,
    input  logic                    pcie_lnk_up,
    // UART transmit (to the pad-side serializer)
    output logic                    uart_tx_valid,
    output logic [7:0]              uart_tx_data,
    input  logic                    uart_rx_valid,  // a received byte (held until uart_rx_ready)
    input  logic [7:0]              uart_rx_data,
    output logic                    uart_rx_ready,
    // test status
    output logic                    exit_valid,
    output logic [63:0]             exit_code,
    // requests from other dies: a fabric master port (rtl/pkg2/pkg_port.sv); tie lk_req low if unused
    input  logic                    lk_req,
    input  logic                    lk_we,
    input  logic                    lk_line,
    input  logic [63:0]             lk_addr,
    input  logic [63:0]             lk_wdata,
    input  logic [7:0]              lk_wmask,
    input  logic [511:0]            lk_wline,
    input  logic [63:0]             lk_lmask,
    output logic                    lk_gnt,
    output logic [63:0]             lk_rdata,
    output logic [511:0]            lk_rline,
    // this die's requests to other dies: addresses with bit 47 set (rtl/pkg2/pkg_link_pkg.sv).
    // With LINKED = 0 they read 0 like any other unused address.
    output logic                    eg_req,
    output logic                    eg_we,
    output logic                    eg_line,
    output logic [63:0]             eg_addr,
    output logic [63:0]             eg_wdata,
    output logic [7:0]              eg_wmask,
    input  logic                    eg_ack,
    input  logic [511:0]            eg_rline,
    // telemetry
    output logic [NUM_CORES-1:0]    core_stall,
    output logic [63:0]             minstret [NUM_CORES]
);
    localparam logic [63:0] GPU_WIN_BYTES = 64'(GROUPS) << 30;

    logic rst_sync_n;
    reset_sync u_rst (.clk(clk), .rst_n_in(rst_n), .rst_n_out(rst_sync_n));

    // ---------------- fabric masters ----------------
    logic [M-1:0]        m_req, m_we, m_line, m_gnt;
    logic [M-1:0][63:0]  m_addr, m_wdata, m_lmask, m_rdata;
    logic [M-1:0][7:0]   m_wmask;
    /* verilator lint_off UNUSEDSIGNAL */   // master 1, the PCIe endpoint, reads doublewords, not lines
    logic [M-1:0][511:0] m_wline, m_rline;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                inval_valid;
    logic [63:0]         inval_addr;

    // ---------------- CPU ----------------
    logic [NUM_CORES-1:0] msip, mtip, meip, gpu_meip, plic_meip, plic_seip;
    logic                 gpu_irq;
    // M-mode external interrupt: the PLIC's M context, or the GPU controller's
    // own per-hart routing (register 0x600, for bare-metal use without the PLIC)
    assign meip = plic_meip | gpu_meip;
    logic [63:0]          mtime;
    logic [DECODE_WIDTH-1:0] commit_valid [NUM_CORES];
    cpu_cluster #(.NUM_CORES(NUM_CORES), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_cpu (
        .clk(clk), .rst_n(rst_sync_n),
        .req_o(m_req[0]), .we_o(m_we[0]), .line_o(m_line[0]), .addr_o(m_addr[0]),
        .wdata_o(m_wdata[0]), .wmask_o(m_wmask[0]),
        .gnt_i(m_gnt[0]), .rdata_i(m_rdata[0]), .rline_i(m_rline[0]),
        .inval_valid_i(inval_valid), .inval_addr_i(inval_addr),
        .irq_msip_i(msip), .irq_mtip_i(mtip), .irq_meip_i(meip),
        .irq_seip_i(plic_seip), .mtime_i(mtime),
        .core_stall_o(core_stall), .commit_valid_o(commit_valid), .minstret_o(minstret)
    );
    assign m_wline[0] = '0;
    assign m_lmask[0] = '0;

    // ---------------- GPU ----------------
    logic [GROUPS-1:0]       g_clk_en, g_rst_n, g_cfg_we, g_done;
    logic [GROUPS-1:0][31:0] g_cfg_addr, g_cfg_data, g_rd_addr, g_rd_data;
    logic [GROUPS-1:0][15:0] g_cfg_pid, g_pid;

    genvar g;
    generate
        for (g = 0; g < GROUPS; g++) begin : gen_group
            logic gclk;
            clock_gate u_cg (.clk(clk), .en(g_clk_en[g]), .gclk(gclk));
            nand_group #(.UNITS(UNITS), .HIER(1)) u_group (
                .clk(gclk), .rst_n(rst_sync_n & g_rst_n[g]),
                .cfg_we(g_cfg_we[g]), .cfg_addr(g_cfg_addr[g]), .cfg_data(g_cfg_data[g]),
                .cfg_pid(g_cfg_pid[g]), .rd_addr(g_rd_addr[g]), .rd_data(g_rd_data[g]),
                .done(g_done[g]), .pid(g_pid[g])
            );
        end
    endgenerate

    logic        gm_req, gm_we, gm_ack;
    logic [63:0] gm_addr, gm_wdata, gm_rdata;
    logic [7:0]  gm_wmask;
    gpu_ctrl #(.GROUPS(GROUPS), .UNITS(UNITS), .DMA_CH(DMA_CH), .LANES(LANES), .NUM_HARTS(NUM_CORES),
               .GPU_REGS(GPU_REGS), .GPU_WIN(GPU_WIN)) u_gpu (
        .clk(clk), .rst_n(rst_sync_n),
        .gm_req(gm_req), .gm_we(gm_we), .gm_addr(gm_addr), .gm_wdata(gm_wdata), .gm_wmask(gm_wmask),
        .gm_ack(gm_ack), .gm_rdata(gm_rdata),
        .g_clk_en(g_clk_en), .g_rst_n(g_rst_n), .g_cfg_we(g_cfg_we), .g_cfg_addr(g_cfg_addr),
        .g_cfg_data(g_cfg_data), .g_cfg_pid(g_cfg_pid), .g_rd_addr(g_rd_addr), .g_rd_data(g_rd_data),
        .g_done(g_done),
        .l_req(m_req[GM+1:2]), .l_we(m_we[GM+1:2]), .l_line(m_line[GM+1:2]), .l_addr(m_addr[GM+1:2]),
        .l_wline(m_wline[GM+1:2]), .l_lmask(m_lmask[GM+1:2]), .l_gnt(m_gnt[GM+1:2]), .l_rline(m_rline[GM+1:2]),
        .irq_meip(gpu_meip), .irq_any(gpu_irq)
    );
    assign m_wdata[GM+1:2] = '0;
    assign m_wmask[GM+1:2] = '0;

    // ---------------- links to other dies ----------------
    assign m_req[M-1]   = lk_req;
    assign m_we[M-1]    = lk_we;
    assign m_line[M-1]  = lk_line;
    assign m_addr[M-1]  = lk_addr;
    assign m_wdata[M-1] = lk_wdata;
    assign m_wmask[M-1] = lk_wmask;
    assign m_wline[M-1] = lk_wline;
    assign m_lmask[M-1] = lk_lmask;
    assign lk_gnt       = m_gnt[M-1];
    assign lk_rdata     = m_rdata[M-1];
    assign lk_rline     = m_rline[M-1];

    // ---------------- PCIe endpoint (0x2100_0000, fabric master 1) ----------------
    // This chip as a device of a BriansSupercompute board: the host reads and
    // writes this chip's memory through the endpoint's BAR, and the two share a
    // mailbox (pcie_ep.sv, PLIC source 3).
    logic        pm_req, pm_we, pcie_irq;
    logic [7:0]  pm_addr;
    logic [63:0] pm_wdata, pm_rdata;

    pcie_ep #(.BAR_BASE(RAM_BASE), .BAR_BYTES(PCIE_BAR_BYTES)) u_pcie_ep (
        .clk(clk), .rst_n(rst_sync_n),
        .lnk_req_i(pcie_lnk_req), .lnk_we_i(pcie_lnk_we), .lnk_addr_i(pcie_lnk_addr),
        .lnk_wdata_i(pcie_lnk_wdata), .lnk_wmask_i(pcie_lnk_wmask),
        .lnk_ready_o(pcie_lnk_ready), .lnk_rdata_o(pcie_lnk_rdata), .lnk_up_i(pcie_lnk_up),
        .m_req_o(m_req[1]), .m_we_o(m_we[1]), .m_line_o(m_line[1]), .m_addr_o(m_addr[1]),
        .m_wdata_o(m_wdata[1]), .m_wmask_o(m_wmask[1]), .m_gnt_i(m_gnt[1]), .m_rdata_i(m_rdata[1]),
        .io_req_i(pm_req), .io_we_i(pm_we), .io_addr_i(pm_addr), .io_wdata_i(pm_wdata),
        .io_rdata_o(pm_rdata),
        .irq_o(pcie_irq)
    );
    assign m_wline[1] = '0;
    assign m_lmask[1] = '0;

    // ---------------- BriansBonerCores 3SAT/2SAT Accelerator (0x3000_2000) ----------------
    logic        bm_req, bm_we;
    logic [7:0]  bm_addr;
    logic [31:0] bm_wdata;
    logic [63:0] bm_rdata;
    logic        beng_req_valid, beng_req_ready, beng_rsp_valid, beng_flush;
    /* verilator lint_off UNUSEDSIGNAL */   // the channel's address bits only
    logic [27:0] beng_req_addr;
    /* verilator lint_on UNUSEDSIGNAL */
    /* verilator lint_off PINCONNECTEMPTY */
    boner_omnibus_mmio u_boner (
        .aclk(clk), .aresetn(rst_sync_n),
        .s_axi_awaddr(bm_addr), .s_axi_awvalid(bm_req && bm_we), .s_axi_awready(),
        .s_axi_wdata(bm_wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(bm_req && bm_we), .s_axi_wready(),
        .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
        .s_axi_araddr(bm_addr), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1),
        .c_raddr(bm_addr), .c_rdata(bm_rdata),
        .e_req_valid(beng_req_valid), .e_req_ready(beng_req_ready), .e_req_addr(beng_req_addr),
        .e_rsp_valid(beng_rsp_valid), .e_rsp_rdata(hbm_rsp_rdata[NCH-1]), .e_flush(beng_flush)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------- 512-Bit 4,096-Var HBM3 Clause Streamer (HBM Channel NCH-1) ----------------
    logic [NCH-1:0]          fab_hbm_req_valid, fab_hbm_req_ready, fab_hbm_req_we, fab_hbm_rsp_valid;
    logic [NCH-1:0][CAW-1:0] fab_hbm_req_addr;
    logic [NCH-1:0][511:0]   fab_hbm_req_wdata;
    logic [NCH-1:0][63:0]    fab_hbm_req_wmask;
    logic [NCH-1:0][TW-1:0]  fab_hbm_req_tag;

    logic           bhbm_start, bhbm_req_valid, bhbm_req_ready, bhbm_rsp_valid, bhbm_busy, bhbm_done, bhbm_conflict;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]    bhbm_base_addr;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [CAW-1:0] bhbm_req_addr;
    logic [15:0]    bhbm_beats, bhbm_processed;
    logic           bhbm_clear, bhbm_assign_we, bhbm_assign_t, bhbm_assign_f;
    logic [11:0]    bhbm_assign_var, bhbm_probe_var;
    logic [1:0]     bhbm_probe;

    boner_hbm_streamer_4k #(.CAW(CAW)) u_boner_hbm4k (
        .clk(clk), .rst_n(rst_sync_n),
        .seed_we(1'b0), .seed_bank(4'd0), .seed_trues(256'd0), .seed_falses(256'd0),
        .clear_all(bhbm_clear), .assign_we(bhbm_assign_we), .assign_var(bhbm_assign_var),
        .assign_true(bhbm_assign_t), .assign_false(bhbm_assign_f),
        .probe_var(bhbm_probe_var), .probe(bhbm_probe),
        .start(bhbm_start), .base_line_addr(CAW'(bhbm_base_addr)), .num_hbm_beats(bhbm_beats),
        .hbm_req_valid(bhbm_req_valid), .hbm_req_ready(bhbm_req_ready),
        .hbm_req_addr(bhbm_req_addr),
        .hbm_rsp_valid(bhbm_rsp_valid),
        .hbm_rsp_rdata(hbm_rsp_rdata[NCH-1]),
        .busy(bhbm_busy), .done(bhbm_done), .contradiction(bhbm_conflict),
        .beats_processed(bhbm_processed)
    );

    // channels 0 .. NCH-2 are the fabric's alone; the last one is shared
    generate
        for (g = 0; g < NCH - 1; g++) begin : gen_hbm
            assign hbm_req_valid[g]     = fab_hbm_req_valid[g];
            assign hbm_req_we[g]        = fab_hbm_req_we[g];
            assign hbm_req_addr[g]      = fab_hbm_req_addr[g];
            assign hbm_req_wdata[g]     = fab_hbm_req_wdata[g];
            assign hbm_req_wmask[g]     = fab_hbm_req_wmask[g];
            assign hbm_req_tag[g]       = fab_hbm_req_tag[g];
            assign fab_hbm_req_ready[g] = hbm_req_ready[g];
            assign fab_hbm_rsp_valid[g] = hbm_rsp_valid[g];
        end
    endgenerate
    hbm_share #(.CAW(CAW), .TW(TW), .S_TAG(M), .E_TAG(M + 1)) u_share (
        .clk(clk), .rst_n(rst_sync_n),
        .f_valid(fab_hbm_req_valid[NCH-1]), .f_ready(fab_hbm_req_ready[NCH-1]), .f_we(fab_hbm_req_we[NCH-1]),
        .f_addr(fab_hbm_req_addr[NCH-1]), .f_wdata(fab_hbm_req_wdata[NCH-1]), .f_wmask(fab_hbm_req_wmask[NCH-1]),
        .f_tag(fab_hbm_req_tag[NCH-1]), .f_rsp_valid(fab_hbm_rsp_valid[NCH-1]),
        .s_valid(bhbm_req_valid), .s_ready(bhbm_req_ready), .s_addr(bhbm_req_addr), .s_rsp_valid(bhbm_rsp_valid),
        .e_valid(beng_req_valid), .e_ready(beng_req_ready), .e_addr(CAW'(beng_req_addr)),
        .e_rsp_valid(beng_rsp_valid), .e_flush(beng_flush),
        .hbm_valid(hbm_req_valid[NCH-1]), .hbm_ready(hbm_req_ready[NCH-1]), .hbm_we(hbm_req_we[NCH-1]),
        .hbm_addr(hbm_req_addr[NCH-1]), .hbm_wdata(hbm_req_wdata[NCH-1]), .hbm_wmask(hbm_req_wmask[NCH-1]),
        .hbm_tag(hbm_req_tag[NCH-1]), .rsp_valid(hbm_rsp_valid[NCH-1]), .rsp_tag(hbm_rsp_tag[NCH-1])
    );

    // ---------------- fabric and devices ----------------
    logic        io_req, io_we, io_line, io_busy, io_ack;
    logic [63:0] io_addr, io_wdata, io_rdata;
    logic [7:0]  io_wmask;
    logic [511:0] io_rline;
    // device requests: other dies' addresses leave through the links, the rest go to chip_periph
    wire          io_out = LINKED && io_addr[63:47] == 17'd1;
    logic         pio_ack;
    logic [63:0]  pio_rdata;
    logic [511:0] pio_rline;
    assign eg_req   = io_req && io_out;
    assign eg_we    = io_we;
    assign eg_line  = io_line;
    assign eg_addr  = io_addr;
    assign eg_wdata = io_wdata;
    assign eg_wmask = io_wmask;
    assign io_ack   = io_out ? eg_ack : pio_ack;
    assign io_rdata = io_out ? eg_rline[63:0] : pio_rdata;
    assign io_rline = io_out ? eg_rline : pio_rline;
    chip_fabric #(.M(M), .NCH(NCH), .CAW(CAW), .TW(TW), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES)) u_fabric (
        .clk(clk), .rst_n(rst_sync_n),
        .m_req(m_req), .m_we(m_we), .m_line(m_line), .m_addr(m_addr), .m_wdata(m_wdata), .m_wmask(m_wmask),
        .m_wline(m_wline), .m_lmask(m_lmask), .m_gnt(m_gnt), .m_rdata(m_rdata), .m_rline(m_rline),
        .inval_valid(inval_valid), .inval_addr(inval_addr),
        .hbm_req_valid(fab_hbm_req_valid), .hbm_req_ready(fab_hbm_req_ready), .hbm_req_we(fab_hbm_req_we),
        .hbm_req_addr(fab_hbm_req_addr), .hbm_req_wdata(fab_hbm_req_wdata), .hbm_req_wmask(fab_hbm_req_wmask),
        .hbm_req_tag(fab_hbm_req_tag), .hbm_rsp_valid(fab_hbm_rsp_valid), .hbm_rsp_tag(hbm_rsp_tag),
        .hbm_rsp_rdata(hbm_rsp_rdata),
        .io_req(io_req), .io_we(io_we), .io_line(io_line), .io_addr(io_addr), .io_wdata(io_wdata),
        .io_wmask(io_wmask), .io_busy(io_busy), .io_ack(io_ack), .io_rdata(io_rdata), .io_rline(io_rline)
    );

    chip_periph #(.NUM_HARTS(NUM_CORES), .NCH(NCH), .RAM_BASE(RAM_BASE), .GPU_REGS(GPU_REGS), .GPU_WIN(GPU_WIN),
                  .GPU_WIN_BYTES(GPU_WIN_BYTES)) u_periph (
        .clk(clk), .rst_n(rst_sync_n),
        .io_req(io_req && !io_out), .io_we(io_we), .io_line(io_line), .io_addr(io_addr), .io_wdata(io_wdata),
        .io_wmask(io_wmask), .io_busy(io_busy), .io_ack(pio_ack), .io_rdata(pio_rdata), .io_rline(pio_rline),
        .gm_req(gm_req), .gm_we(gm_we), .gm_addr(gm_addr), .gm_wdata(gm_wdata), .gm_wmask(gm_wmask),
        .gm_ack(gm_ack), .gm_rdata(gm_rdata),
        .bm_req(bm_req), .bm_we(bm_we), .bm_addr(bm_addr), .bm_wdata(bm_wdata), .bm_rdata(bm_rdata),
        .bhbm_start(bhbm_start), .bhbm_base_addr(bhbm_base_addr), .bhbm_beats(bhbm_beats),
        .bhbm_busy(bhbm_busy), .bhbm_done(bhbm_done), .bhbm_conflict(bhbm_conflict), .bhbm_processed(bhbm_processed),
        .bhbm_clear(bhbm_clear), .bhbm_assign_we(bhbm_assign_we), .bhbm_assign_var(bhbm_assign_var),
        .bhbm_assign_t(bhbm_assign_t), .bhbm_assign_f(bhbm_assign_f),
        .bhbm_probe_var(bhbm_probe_var), .bhbm_probe(bhbm_probe),
        .irq_msip(msip), .irq_mtip(mtip), .mtime_o(mtime),
        .gpu_irq(gpu_irq), .pcie_irq(pcie_irq),
        .pm_req(pm_req), .pm_we(pm_we), .pm_addr(pm_addr), .pm_wdata(pm_wdata), .pm_rdata(pm_rdata), .irq_meip(plic_meip), .irq_seip(plic_seip),
        .uart_tx_valid(uart_tx_valid), .uart_tx_data(uart_tx_data),
        .uart_rx_valid(uart_rx_valid), .uart_rx_data(uart_rx_data), .uart_rx_ready(uart_rx_ready),
        .exit_valid(exit_valid), .exit_code(exit_code)
    );

    wire unused_ok = &{1'b0, g_pid, m_rdata[GM+1:2], commit_valid[0]};
endmodule : brians_chip
