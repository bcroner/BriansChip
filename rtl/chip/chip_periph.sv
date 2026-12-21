// BriansChip memory-mapped devices (the fabric's MMIO slave).
//
//   0x0000_1000  boot ROM (4 KB): every hart jumps to RAM_BASE
//   0x0010_0000  test status (simulation and bring-up): write 0x5555 = pass,
//                (code << 16) | 0x3333 = fail
//   0x0200_0000  CLINT: msip (4 bytes per hart), mtimecmp at +0x4000 (8 bytes
//                per hart), mtime at +0xBFF8
//   0x1000_0000  UART (16550-style): transmit holding register; line status
//                (byte 5) always reports transmitter empty
//   0x2000_0000  GPU controller registers  } forwarded to gpu_ctrl
//   GPU_WIN      GPU group windows         }
// Anything else reads 0 and ignores writes.
module chip_periph #(
    parameter int unsigned NUM_HARTS = 4,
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
    // interrupts
    output logic [NUM_HARTS-1:0] irq_msip,
    output logic [NUM_HARTS-1:0] irq_mtip,
    output logic [63:0]          mtime_o,         // the CLINT time (the cores' time CSR)
    // devices
    output logic                 uart_tx_valid,
    output logic [7:0]           uart_tx_data,
    output logic                 exit_valid,
    output logic [63:0]          exit_code
);
    localparam logic [63:0] BOOT     = 64'h0000_1000;
    localparam logic [63:0] FINISHER = 64'h0010_0000;
    localparam logic [63:0] CLINT    = 64'h0200_0000;
    localparam logic [63:0] UART     = 64'h1000_0000;

    // boot ROM, for RAM_BASE = 0x8000_0000: addi t0, x0, 1 ; slli t0, t0, 31 ; jr t0
    localparam logic [31:0] ROM0 = 32'h0010_0293;   // addi t0, zero, 1
    localparam logic [31:0] ROM1 = 32'h01F2_9293;   // slli t0, t0, 31
    localparam logic [31:0] ROM2 = 32'h0002_8067;   // jalr zero, 0(t0)
    localparam logic [31:0] NOP  = 32'h0000_0013;
    wire [511:0] rom_line = {{13{NOP}}, ROM2, ROM1, ROM0};

    logic [63:0] mtime;
    assign mtime_o = mtime;
    logic [63:0] mtimecmp [NUM_HARTS];

    wire  is_gpu = (io_addr >= GPU_REGS && io_addr < GPU_REGS + 64'h1_0000) ||
                   (io_addr >= GPU_WIN  && io_addr < GPU_WIN + GPU_WIN_BYTES);
    wire  [63:0] coff = io_addr - CLINT;

    assign io_busy  = 1'b0;
    assign gm_req   = io_req && is_gpu;
    assign gm_we    = io_we;
    assign gm_addr  = io_addr;
    assign gm_wdata = io_wdata;
    assign gm_wmask = io_wmask;
    assign io_ack   = io_req && (!is_gpu || gm_ack);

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
        end else if (io_addr >= UART && io_addr < UART + 64'h100 && io_addr[7:3] == 5'd0) begin
            io_rdata = 64'h60 << 40;   // line status: transmitter empty
        end else if (is_gpu) begin
            io_rdata = gm_rdata;
        end
    end

    always_comb
        for (int h = 0; h < int'(NUM_HARTS); h++) irq_mtip[h] = mtime >= mtimecmp[h];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mtime         <= '0;
            irq_msip      <= '0;
            uart_tx_valid <= 1'b0;
            uart_tx_data  <= '0;
            exit_valid    <= 1'b0;
            exit_code     <= '0;
            for (int h = 0; h < int'(NUM_HARTS); h++) mtimecmp[h] <= '1;
        end else begin
            mtime         <= mtime + 64'd1;
            uart_tx_valid <= 1'b0;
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
                end else if (io_addr == UART && io_wmask[0]) begin
                    uart_tx_valid <= 1'b1;
                    uart_tx_data  <= io_wdata[7:0];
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
