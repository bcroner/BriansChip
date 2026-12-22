// BriansChip GPU controller: the CPU's view of the BriansArch groups.
//
// Registers (64-bit, at GPU_REGS + offset; k = 0 .. GROUPS/64-1):
//   0x000          INFO (read): [15:0] groups, [23:16] DMA channels,
//                  [31:24] lanes per channel, [63:32] units per group
//   0x008          PID: process id used by CPU writes through the group windows
//   0x100 + 8k     CLK_EN: group clock enables (groups 64k..64k+63); 0 at reset
//   0x200 + 8k     RESET: 1 holds the group in reset; all 1 at reset
//   0x300 + 8k     DONE (read): the groups' done outputs
//   0x400 + 8k     IRQ_EN: interrupt when the group finishes
//   0x500 + 8k     IRQ_PEND: set when done rises; write 1 to clear
//   0x600          HART_IRQ: bit h sends the GPU interrupt to hart h (MEIP)
//   0x608          DMA_IRQ_EN: bit c, interrupt when channel c finishes
//   0x610          DMA_IRQ_PEND: write 1 to clear
//   0x1000 + 0x40c DMA channel c (see gpu_dma.sv):
//                  +0x00 SRC, +0x08 DST, +0x10 COUNT, +0x18 GROUP, +0x20 PID,
//                  +0x28 RD_ADDR, +0x30 RUN, +0x38 STRIDE (write-only), and
//                  CTRL at 0x1800 + 8c: write bit0 = start, bit1 = mode
//                  (0 load, 1 readback); read bit0 = busy, bit1 = done since start
//
// Group windows: GPU_WIN + (g << 30) + 4 * a reads and writes 32-bit word a
// of group g's configuration/read space (nand_group.sv): writes go to the
// configuration bus with PID, reads to the read bus. A window access to a
// group a DMA channel owns waits until the channel releases it.
module gpu_ctrl #(
    parameter int unsigned GROUPS    = 256,
    parameter int unsigned UNITS     = 256,
    parameter int unsigned DMA_CH    = 16,
    parameter int unsigned LANES     = 4,
    parameter int unsigned NUM_HARTS = 4,
    parameter logic [63:0] GPU_REGS  = 64'h2000_0000,
    parameter logic [63:0] GPU_WIN   = 64'h100_0000_0000,
    localparam int unsigned GB       = (GROUPS > 1) ? $clog2(GROUPS) : 1,
    localparam int unsigned GW       = (GROUPS + 63) / 64,
    localparam int unsigned NL       = DMA_CH * LANES
)(
    input  logic                      clk,
    input  logic                      rst_n,
    // MMIO from chip_periph
    input  logic                      gm_req,
    input  logic                      gm_we,
    input  logic [63:0]               gm_addr,
    input  logic [63:0]               gm_wdata,
    input  logic [7:0]                gm_wmask,
    output logic                      gm_ack,
    output logic [63:0]               gm_rdata,
    // the groups
    output logic [GROUPS-1:0]         g_clk_en,
    output logic [GROUPS-1:0]         g_rst_n,
    output logic [GROUPS-1:0]         g_cfg_we,
    output logic [GROUPS-1:0][31:0]   g_cfg_addr,
    output logic [GROUPS-1:0][31:0]   g_cfg_data,
    output logic [GROUPS-1:0][15:0]   g_cfg_pid,
    output logic [GROUPS-1:0][31:0]   g_rd_addr,
    input  logic [GROUPS-1:0][31:0]   g_rd_data,
    input  logic [GROUPS-1:0]         g_done,
    // DMA lanes (fabric masters)
    output logic [NL-1:0]             l_req,
    output logic [NL-1:0]             l_we,
    output logic [NL-1:0]             l_line,
    output logic [NL-1:0][63:0]       l_addr,
    output logic [NL-1:0][511:0]      l_wline,
    output logic [NL-1:0][63:0]       l_lmask,
    input  logic [NL-1:0]             l_gnt,
    input  logic [NL-1:0][511:0]      l_rline,
    // interrupts
    output logic [NUM_HARTS-1:0]      irq_meip,
    output logic                      irq_any         // an enabled interrupt is pending (PLIC source)
);
    // ---------------- registers ----------------
    logic [15:0]           pid;
    logic [GW*64-1:0]      clk_en, rst_hold, irq_en, irq_pend;
    logic [NUM_HARTS-1:0]  hart_irq;
    logic [DMA_CH-1:0]     dma_irq_en, dma_irq_pend, dma_done_sticky;
    logic [GROUPS-1:0]     done_q;
    logic [63:0]           d_src [DMA_CH], d_dst [DMA_CH];
    logic [31:0]           d_count [DMA_CH], d_rd [DMA_CH], d_run [DMA_CH], d_stride [DMA_CH];
    logic [GB-1:0]         d_group [DMA_CH];
    logic [15:0]           d_pid [DMA_CH];
    logic [DMA_CH-1:0]     d_start, d_mode, d_busy, d_done;

    wire [63:0] roff = gm_addr - GPU_REGS;
    wire        is_reg = gm_addr >= GPU_REGS && gm_addr < GPU_REGS + 64'h1_0000;
    wire [63:0] woff = gm_addr - GPU_WIN;
    wire [GB-1:0] wgrp = GB'(woff >> 30);
    wire [31:0] wword = 32'(woff[29:2]);     // even: the bus address is doubleword aligned

    assign g_clk_en = clk_en[GROUPS-1:0];
    assign g_rst_n  = ~rst_hold[GROUPS-1:0];

    // ---------------- group ownership ----------------
    logic [GROUPS-1:0]       owned;
    logic [DMA_CH-1:0]       own_req, own_gnt;
    logic [DMA_CH-1:0][GB-1:0] own_grp;
    always_comb begin
        logic [GROUPS-1:0] taken;
        taken   = owned;
        own_gnt = '0;
        for (int c = 0; c < int'(DMA_CH); c++)
            if (own_req[c] && !taken[own_grp[c]]) begin
                own_gnt[c] = 1'b1;
                taken[own_grp[c]] = 1'b1;
            end
    end

    // ---------------- DMA channels ----------------
    logic [DMA_CH-1:0]         c_we, c_rd;
    logic [DMA_CH-1:0][31:0]   c_addr, c_data, c_rda;
    logic [DMA_CH-1:0][15:0]   c_pid;
    genvar c;
    generate
        for (c = 0; c < DMA_CH; c++) begin : gen_dma
            gpu_dma #(.LANES(LANES), .GB(GB)) u_dma (
                .clk(clk), .rst_n(rst_n),
                .start(d_start[c]), .mode(d_mode[c]), .src(d_src[c]), .dst(d_dst[c]),
                .count(d_count[c]), .group(d_group[c]), .pid(d_pid[c]), .rd_addr(d_rd[c]),
                .run(d_run[c]), .stride(d_stride[c]),
                .busy(d_busy[c]), .done_pulse(d_done[c]),
                .own_req(own_req[c]), .own_gnt(own_gnt[c]), .grp(own_grp[c]),
                .cfg_we(c_we[c]), .cfg_addr(c_addr[c]), .cfg_data(c_data[c]), .cfg_pid(c_pid[c]),
                .rd_en(c_rd[c]), .rd_addr_o(c_rda[c]), .rd_data(g_rd_data[own_grp[c]]),
                .l_req(l_req[c*LANES +: LANES]), .l_we(l_we[c*LANES +: LANES]), .l_line(l_line[c*LANES +: LANES]),
                .l_addr(l_addr[c*LANES +: LANES]), .l_wline(l_wline[c*LANES +: LANES]),
                .l_lmask(l_lmask[c*LANES +: LANES]), .l_gnt(l_gnt[c*LANES +: LANES]),
                .l_rline(l_rline[c*LANES +: LANES])
            );
        end
    endgenerate

    // ---------------- window accesses (two cycles: low word, then high) ----------------
    logic ph;
    wire  is_win = gm_req && !is_reg;
    wire  win_go = is_win && !owned[wgrp];
    wire  w_lo   = win_go && !ph && gm_we && |gm_wmask[3:0];
    wire  w_hi   = win_go &&  ph && gm_we && |gm_wmask[7:4];
    logic [31:0] lo_q;

    // the groups' buses: the owning channel, or the window
    always_comb begin
        g_cfg_we   = '0;
        g_cfg_addr = '0;
        g_cfg_data = '0;
        g_cfg_pid  = '0;
        g_rd_addr  = '0;
        for (int k = 0; k < int'(DMA_CH); k++) begin
            if (d_busy[k] && owned[own_grp[k]]) begin
                g_cfg_we[own_grp[k]]   = c_we[k];
                g_cfg_addr[own_grp[k]] = c_addr[k];
                g_cfg_data[own_grp[k]] = c_data[k];
                g_cfg_pid[own_grp[k]]  = c_pid[k];
                g_rd_addr[own_grp[k]]  = c_rda[k];
            end
        end
        if (win_go) begin
            g_cfg_we[wgrp]   = w_lo || w_hi;
            g_cfg_addr[wgrp] = ph ? wword + 32'd1 : wword;
            g_cfg_data[wgrp] = ph ? gm_wdata[63:32] : gm_wdata[31:0];
            g_cfg_pid[wgrp]  = pid;
            g_rd_addr[wgrp]  = ph ? wword + 32'd1 : wword;
        end
    end

    // ---------------- register reads ----------------
    function automatic logic [63:0] word_of(input logic [GW*64-1:0] v, input logic [63:0] k);
        logic [63:0] r;
        r = '0;
        for (int i = 0; i < int'(GW); i++) if (64'(i) == k) r = v[64*i +: 64];
        return r;
    endfunction
    logic [GW*64-1:0] done_w;
    always_comb begin
        done_w = '0;
        done_w[GROUPS-1:0] = g_done;
    end

    always_comb begin
        gm_rdata = '0;
        gm_ack   = 1'b0;
        if (gm_req && is_reg) begin
            gm_ack = 1'b1;
            if (roff == 64'h000) gm_rdata = {32'(UNITS), 8'(LANES), 8'(DMA_CH), 16'(GROUPS)};
            else if (roff == 64'h008) gm_rdata = 64'(pid);
            else if (roff >= 64'h100 && roff < 64'h180) gm_rdata = word_of(clk_en,   (roff - 64'h100) >> 3);
            else if (roff >= 64'h200 && roff < 64'h280) gm_rdata = word_of(rst_hold, (roff - 64'h200) >> 3);
            else if (roff >= 64'h300 && roff < 64'h380) gm_rdata = word_of(done_w,   (roff - 64'h300) >> 3);
            else if (roff >= 64'h400 && roff < 64'h480) gm_rdata = word_of(irq_en,   (roff - 64'h400) >> 3);
            else if (roff >= 64'h500 && roff < 64'h580) gm_rdata = word_of(irq_pend, (roff - 64'h500) >> 3);
            else if (roff == 64'h600) gm_rdata = 64'(hart_irq);
            else if (roff == 64'h608) gm_rdata = 64'(dma_irq_en);
            else if (roff == 64'h610) gm_rdata = 64'(dma_irq_pend);
            else if (roff >= 64'h1800 && roff < 64'h1800 + 64'(8 * DMA_CH))
                for (int k = 0; k < int'(DMA_CH); k++)
                    if (64'(k) == ((roff - 64'h1800) >> 3)) gm_rdata = {62'd0, dma_done_sticky[k], d_busy[k]};
        end else if (win_go && ph) begin
            gm_ack   = 1'b1;
            gm_rdata = {g_rd_data[wgrp], lo_q};
        end
    end

    // ---------------- register writes, interrupts ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pid <= '0; clk_en <= '0; rst_hold <= '1; irq_en <= '0; irq_pend <= '0;
            hart_irq <= '0; dma_irq_en <= '0; dma_irq_pend <= '0; dma_done_sticky <= '0;
            done_q <= '0; owned <= '0; ph <= 1'b0; lo_q <= '0;
            d_start <= '0; d_mode <= '0;
            for (int k = 0; k < int'(DMA_CH); k++) begin
                d_src[k] <= '0; d_dst[k] <= '0; d_count[k] <= '0; d_rd[k] <= '0;
                d_run[k] <= 32'd1; d_stride[k] <= '0; d_group[k] <= '0; d_pid[k] <= '0;
            end
        end else begin
            d_start <= '0;
            // done edges
            done_q <= g_done;
            for (int g = 0; g < int'(GROUPS); g++)
                if (g_done[g] && !done_q[g] && !rst_hold[g]) irq_pend[g] <= 1'b1;
            for (int k = 0; k < int'(DMA_CH); k++)
                if (d_done[k]) begin
                    dma_irq_pend[k]    <= 1'b1;
                    dma_done_sticky[k] <= 1'b1;
                end
            // ownership
            for (int k = 0; k < int'(DMA_CH); k++) begin
                if (own_gnt[k]) owned[own_grp[k]] <= 1'b1;
                if (d_done[k])  owned[own_grp[k]] <= 1'b0;
            end
            // window phase
            if (win_go) begin
                ph <= !ph;
                if (!ph) lo_q <= g_rd_data[wgrp];
            end
            // register writes (whole doublewords)
            if (gm_req && is_reg && gm_we) begin
                if (roff == 64'h008) pid <= gm_wdata[15:0];
                else if (roff >= 64'h100 && roff < 64'h180) begin
                    for (int i = 0; i < int'(GW); i++) if (64'(i) == (roff - 64'h100) >> 3) clk_en[64*i +: 64]   <= gm_wdata;
                end else if (roff >= 64'h200 && roff < 64'h280) begin
                    for (int i = 0; i < int'(GW); i++) if (64'(i) == (roff - 64'h200) >> 3) rst_hold[64*i +: 64] <= gm_wdata;
                end else if (roff >= 64'h400 && roff < 64'h480) begin
                    for (int i = 0; i < int'(GW); i++) if (64'(i) == (roff - 64'h400) >> 3) irq_en[64*i +: 64]   <= gm_wdata;
                end else if (roff >= 64'h500 && roff < 64'h580) begin
                    for (int i = 0; i < int'(GW); i++) if (64'(i) == (roff - 64'h500) >> 3) irq_pend[64*i +: 64] <= irq_pend[64*i +: 64] & ~gm_wdata;
                end else if (roff == 64'h600) hart_irq <= gm_wdata[NUM_HARTS-1:0];
                else if (roff == 64'h608) dma_irq_en <= gm_wdata[DMA_CH-1:0];
                else if (roff == 64'h610) dma_irq_pend <= dma_irq_pend & ~gm_wdata[DMA_CH-1:0];
                else if (roff >= 64'h1000 && roff < 64'h1000 + 64'(64 * DMA_CH)) begin
                    for (int k = 0; k < int'(DMA_CH); k++)
                        if (64'(k) == (roff - 64'h1000) >> 6)
                            case (roff[5:3])
                                3'd0: d_src[k]    <= gm_wdata;
                                3'd1: d_dst[k]    <= gm_wdata;
                                3'd2: d_count[k]  <= gm_wdata[31:0];
                                3'd3: d_group[k]  <= GB'(gm_wdata);
                                3'd4: d_pid[k]    <= gm_wdata[15:0];
                                3'd5: d_rd[k]     <= gm_wdata[31:0];
                                3'd6: d_run[k]    <= gm_wdata[31:0];
                                default: d_stride[k] <= gm_wdata[31:0];
                            endcase
                end else if (roff >= 64'h1800 && roff < 64'h1800 + 64'(8 * DMA_CH)) begin
                    for (int k = 0; k < int'(DMA_CH); k++)
                        if (64'(k) == (roff - 64'h1800) >> 3 && gm_wdata[0] && !d_busy[k]) begin
                            d_start[k] <= 1'b1;
                            d_mode[k]  <= gm_wdata[1];
                            dma_done_sticky[k] <= 1'b0;
                        end
                end
            end
        end
    end

    wire any_irq = |(irq_pend & irq_en) || |(dma_irq_pend & dma_irq_en);
    assign irq_meip = any_irq ? hart_irq : '0;
    assign irq_any  = any_irq;

    wire unused_ok = &{1'b0, gm_wmask[7:4], woff[63:30], woff[1:0], c_rd, GPU_WIN[0]};
endmodule : gpu_ctrl
