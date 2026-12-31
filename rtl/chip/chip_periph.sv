// BriansChip memory-mapped devices (the fabric's MMIO slave).
//
//   0x0000_1000  boot ROM (4 KB): every hart jumps to RAM_BASE
//   0x0010_0000  test status (simulation and bring-up): write 0x5555 = pass,
//                (code << 16) | 0x3333 = fail
//   0x0200_0000  CLINT: msip (4 bytes per hart), mtimecmp at +0x4000 (8 bytes
//                per hart), mtime at +0xBFF8
//   0x0C00_0000  PLIC (SiFive register map; contexts 2h = hart h M mode,
//                2h+1 = hart h S mode). Source 1: UART. Source 2: GPU
//                (group-done or DMA interrupt pending and enabled).
//   0x1000_0000  UART: 16550A (uart16550.sv; the Linux 8250 and OpenSBI
//                drivers), byte registers at offsets 0-7
//   0x2000_0000  GPU controller registers  } forwarded to gpu_ctrl
//   GPU_WIN      GPU group windows         }
//   0x2100_0000  PCIe endpoint registers (pcie_ep.sv): the mailbox this chip
//                shares with a BriansSupercompute host, its status and the
//                count of host accesses. PLIC source 3 is the endpoint.
// Anything else reads 0 and ignores writes.
module chip_periph #(
    parameter int unsigned NUM_HARTS = 4,
    parameter int unsigned NCH       = 128,           // HBM pseudo-channels (reported at 0x3000_20A0)
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] GPU_REGS  = 64'h2000_0000,
    parameter logic [63:0] GPU_WIN   = 64'h100_0000_0000,
    parameter logic [63:0] GPU_WIN_BYTES = 64'h100_0000_0000
)(
    input  logic                 clk,
    input  logic                 rst_n,
    // from the fabric
    input  logic                 io_req,
    input  logic                 io_we,
    input  logic                 io_line,
    input  logic [63:0]          io_addr,
    input  logic [63:0]          io_wdata,
    input  logic [7:0]           io_wmask,
    output logic                 io_busy,
    output logic                 io_ack,
    output logic [63:0]          io_rdata,
    output logic [511:0]         io_rline,
    // to the GPU controller
    output logic                 gm_req,
    output logic                 gm_we,
    output logic [63:0]          gm_addr,
    output logic [63:0]          gm_wdata,
    output logic [7:0]           gm_wmask,
    input  logic                 gm_ack,
    input  logic [63:0]          gm_rdata,
    // to BriansBonerCores MMIO accelerator (0x3000_2000): 32-bit registers.
    // The bus address is doubleword aligned, so a write goes to the half its
    // byte mask selects; a read returns both halves of the doubleword.
    output logic                 bm_req,
    output logic                 bm_we,
    output logic [7:0]           bm_addr,
    output logic [31:0]          bm_wdata,
    input  logic [63:0]          bm_rdata,
    // to 512-bit 4,096-var HBM3 Clause Streamer
    output logic                 bhbm_start,
    output logic [31:0]          bhbm_base_addr,
    output logic [15:0]          bhbm_beats,
    input  logic                 bhbm_busy,
    input  logic                 bhbm_done,
    input  logic                 bhbm_conflict,
    input  logic [15:0]          bhbm_processed,
    output logic                 bhbm_clear,       // 0xA0 bit 31: clear every variable
    output logic                 bhbm_assign_we,   // 0xA0: set one variable's true/false bits
    output logic [11:0]          bhbm_assign_var,
    output logic                 bhbm_assign_t,
    output logic                 bhbm_assign_f,
    output logic [11:0]          bhbm_probe_var,   // 0xA4: variable to read back
    input  logic [1:0]           bhbm_probe,
    // interrupts
    output logic [NUM_HARTS-1:0] irq_msip,
    output logic [NUM_HARTS-1:0] irq_mtip,
    output logic [63:0]          mtime_o,         // the CLINT time (the cores' time CSR)
    input  logic                 gpu_irq,         // GPU interrupt pending (PLIC source 2)
    input  logic                 pcie_irq,        // the host left a mailbox word (PLIC source 3)
    // to the PCIe endpoint's registers (0x2100_0000)
    output logic                 pm_req,
    output logic                 pm_we,
    output logic [7:0]           pm_addr,
    output logic [63:0]          pm_wdata,
    input  logic [63:0]          pm_rdata,
    output logic [NUM_HARTS-1:0] irq_meip,        // from the PLIC
    output logic [NUM_HARTS-1:0] irq_seip,
    // devices
    output logic                 uart_tx_valid,
    output logic [7:0]           uart_tx_data,
    input  logic                 uart_rx_valid,
    input  logic [7:0]           uart_rx_data,
    output logic                 uart_rx_ready,
    output logic                 exit_valid,
    output logic [63:0]          exit_code
);
    localparam logic [63:0] BOOT     = 64'h0000_1000;
    localparam logic [63:0] FINISHER = 64'h0010_0000;
    localparam logic [63:0] CLINT    = 64'h0200_0000;
    localparam logic [63:0] UART     = 64'h1000_0000;
    localparam logic [63:0] PLIC     = 64'h0C00_0000;

    // boot ROM, for RAM_BASE = 0x8000_0000: addi t0, x0, 1 ; slli t0, t0, 31 ; jr t0
    localparam logic [31:0] ROM0 = 32'h0010_0293;   // addi t0, zero, 1
    localparam logic [31:0] ROM1 = 32'h01F2_9293;   // slli t0, t0, 31
    localparam logic [31:0] ROM2 = 32'h0002_8067;   // jalr zero, 0(t0)
    localparam logic [31:0] NOP  = 32'h0000_0013;
    wire [511:0] rom_line = {{13{NOP}}, ROM2, ROM1, ROM0};

    logic [63:0] mtime;
    assign mtime_o = mtime;
    logic [63:0] mtimecmp [NUM_HARTS];

    wire  is_gpu   = (io_addr >= GPU_REGS && io_addr < GPU_REGS + 64'h1_0000) ||
                     (io_addr >= GPU_WIN  && io_addr < GPU_WIN + GPU_WIN_BYTES);
    wire  is_boner = (io_addr[63:8] == 56'h0000_0000_3000_20);
    wire  is_pcie  = (io_addr >= 64'h2100_0000 && io_addr < 64'h2100_0100);
    assign pm_req   = io_req && is_pcie && !io_line;
    assign pm_we    = io_we;
    assign pm_addr  = io_addr[7:0];
    assign pm_wdata = io_wdata;
    wire  bm_hi     = io_we && !(|io_wmask[3:0]);          // a store to the upper word
    assign bm_req   = io_req && is_boner && !io_line;
    assign bm_we    = io_we;
    assign bm_addr  = {io_addr[7:3], bm_hi, 2'b00};
    assign bm_wdata = bm_hi ? io_wdata[63:32] : io_wdata[31:0];
    wire  [63:0] coff = io_addr - CLINT;

    assign io_busy  = 1'b0;
    assign gm_req   = io_req && is_gpu;
    assign gm_we    = io_we;
    assign gm_addr  = io_addr;
    assign gm_wdata = io_wdata;
    assign gm_wmask = io_wmask;
    assign io_ack   = io_req && (!is_gpu || gm_ack);

    // UART and PLIC: one access per request (the fabric holds io_req for
    // exactly one cycle when no wait is needed, as here)
    wire         uart_sel = io_req && !io_line && io_addr >= UART && io_addr < UART + 64'h8;
    wire         plic_sel = io_req && !io_line && io_addr >= PLIC && io_addr < PLIC + 64'h400_0000;
    logic [63:0] uart_rdata, plic_rdata;
    logic        uart_irq, u_tx_valid;
    logic [7:0]  u_tx_data;
    uart16550 u_uart (
        .clk(clk), .rst_n(rst_n),
        .req_i(uart_sel), .we_i(io_we), .wdata_i(io_wdata), .mask_i(io_wmask), .rdata_o(uart_rdata),
        .irq_o(uart_irq), .tx_valid_o(u_tx_valid), .tx_data_o(u_tx_data),
        .rx_valid_i(uart_rx_valid), .rx_data_i(uart_rx_data), .rx_ready_o(uart_rx_ready)
    );
    logic [31:1] plic_src;
    always_comb begin
        plic_src    = '0;
        plic_src[1] = uart_irq;
        plic_src[2] = gpu_irq;
        plic_src[3] = pcie_irq;
    end
    plic #(.NSRC(31), .NHART(NUM_HARTS)) u_plic (
        .clk(clk), .rst_n(rst_n),
        .req_i(plic_sel), .we_i(io_we), .off_i(io_addr[25:0]), .wdata_i(io_wdata), .mask_i(io_wmask),
        .rdata_o(plic_rdata), .src_i(plic_src), .meip_o(irq_meip), .seip_o(irq_seip)
    );

    always_comb begin
        io_rline = '0;
        io_rdata = '0;
        if (io_addr >= BOOT && io_addr < BOOT + 64'h1000) begin
            io_rline = (io_addr[11:6] == 6'd0) ? rom_line : {16{NOP}};
            io_rdata = io_rline[64 * 32'(io_addr[5:3]) +: 64];
        end else if (io_addr >= CLINT && io_addr < CLINT + 64'h1_0000) begin
            if (coff < 64'h4000) begin
                for (int h = 0; h < int'(NUM_HARTS); h++)
                    if (64'(h) / 64'd2 == (coff >> 3)) io_rdata[(h % 2) * 32] = irq_msip[h];
            end else if (coff == 64'hBFF8) io_rdata = mtime;
            else if (coff < 64'hBFF8)
                for (int h = 0; h < int'(NUM_HARTS); h++)
                    if (64'(h) == ((coff - 64'h4000) >> 3)) io_rdata = mtimecmp[h];
        end else if (io_addr >= UART && io_addr < UART + 64'h8) begin
            io_rdata = uart_rdata;
        end else if (io_addr >= PLIC && io_addr < PLIC + 64'h400_0000) begin
            io_rdata = plic_rdata;
        end else if (is_gpu) begin
            io_rdata = gm_rdata;
        end else if (is_pcie) begin
            io_rdata = pm_rdata;
        end else if (is_boner) begin
            io_rdata = bm_rdata;
            if (io_addr[7:3] == 5'b0111_1)       // 0x78/0x7C: HBM streamer status in the upper word
                io_rdata[63:32] = {bhbm_processed, 13'd0, bhbm_conflict, bhbm_done && !bhbm_start, bhbm_busy};  // not the last run's done in the start cycle
            if (io_addr[7:3] == 5'b1010_0)       // 0xA0: NCH; 0xA4: the probed variable {false, true}
                io_rdata = {30'd0, bhbm_probe, 32'(NCH)};
        end
    end

    always_comb
        for (int h = 0; h < int'(NUM_HARTS); h++) irq_mtip[h] = mtime >= mtimecmp[h];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mtime         <= '0;
            bhbm_start    <= 1'b0;
            bhbm_base_addr<= 32'd0;
            bhbm_beats    <= 16'd0;
            bhbm_clear    <= 1'b0;
            bhbm_assign_we<= 1'b0;
            bhbm_assign_var <= 12'd0;
            bhbm_assign_t <= 1'b0;
            bhbm_assign_f <= 1'b0;
            bhbm_probe_var<= 12'd0;
            irq_msip      <= '0;
            uart_tx_valid <= 1'b0;
            uart_tx_data  <= '0;
            exit_valid    <= 1'b0;
            exit_code     <= '0;
            for (int h = 0; h < int'(NUM_HARTS); h++) mtimecmp[h] <= '1;
        end else begin
            mtime         <= mtime + 64'd1;
            bhbm_start    <= 1'b0;
            bhbm_clear    <= 1'b0;
            bhbm_assign_we<= 1'b0;
            if (bm_req && io_we) begin
                if (bm_addr == 8'hA0) begin
                    bhbm_clear      <= bm_wdata[31];
                    bhbm_assign_we  <= !bm_wdata[31];
                    bhbm_assign_var <= bm_wdata[11:0];
                    bhbm_assign_t   <= bm_wdata[16];
                    bhbm_assign_f   <= bm_wdata[17];
                end
                if (bm_addr == 8'hA4) bhbm_probe_var <= bm_wdata[11:0];
                if (bm_addr == 8'h70 && !bhbm_busy) bhbm_base_addr <= bm_wdata;
                if (bm_addr == 8'h74 && !bhbm_busy) bhbm_beats     <= bm_wdata[15:0];
                if (bm_addr == 8'h78) bhbm_start     <= bm_wdata[0];
            end
            uart_tx_valid <= u_tx_valid;      // registered for the testbench
            uart_tx_data  <= u_tx_data;
            exit_valid    <= 1'b0;
            if (io_req && io_we && !is_gpu && !io_line) begin
                if (io_addr >= CLINT && io_addr < CLINT + 64'h1_0000) begin
                    if (coff < 64'h4000) begin
                        for (int h = 0; h < int'(NUM_HARTS); h++)
                            if (64'(h) / 64'd2 == (coff >> 3) && io_wmask[(h % 2) * 4]) irq_msip[h] <= io_wdata[(h % 2) * 32];
                    end else if (coff < 64'hBFF8) begin
                        for (int h = 0; h < int'(NUM_HARTS); h++)
                            if (64'(h) == ((coff - 64'h4000) >> 3))
                                for (int b = 0; b < 8; b++)
                                    if (io_wmask[b]) mtimecmp[h][b*8 +: 8] <= io_wdata[b*8 +: 8];
                    end
                end else if (io_addr == FINISHER && io_wmask[0]) begin
                    if (io_wdata[15:0] == 16'h5555 || io_wdata[15:0] == 16'h3333) begin
                        exit_valid <= 1'b1;
                        exit_code  <= (io_wdata[15:0] == 16'h5555) ? 64'd0 : {48'd0, io_wdata[31:16]};
                    end
                end
            end
        end
    end

    wire unused_ok = &{1'b0, RAM_BASE[0]};
endmodule : chip_periph
