// The PCIe endpoint: this chip as a device of a BriansSupercompute board
// (BriansSupercompute spec section 9, where BriansSupercompute is the board
// boot master and this package appears to it as a PCIe endpoint).
//
// Two sides:
//
//   * the link, driven by the other package's root complex, one doubleword at
//     a time: a request is held until lnk_ready_o. Addresses below
//     BAR_BYTES are this chip's BAR, a window on its memory at BAR_BASE, which
//     the endpoint reaches as a fabric master, so the host reads and writes
//     this chip's HBM. The 256 bytes from BAR_BYTES up are the endpoint's own
//     registers (the mailbox and status), which need no memory access.
//   * the chip's own software, through the MMIO registers below, which read
//     and write the same mailbox and see whether the link is up.
//
// The mailbox is how the two packages talk: the host writes HOST_MBOX, which
// raises an interrupt to this chip's harts (PLIC source 3), and this chip
// answers in EP_MBOX, which the host reads over the link.
//
// Link registers (offsets from BAR_BYTES, as the host sees them):
//   0x00  HOST_MBOX   host writes a word for this chip; reads it back
//   0x08  EP_MBOX     the word this chip left (read only over the link)
//   0x10  EP_STATUS   bit 0 the chip has answered since the last host write
//
// MMIO registers (as this chip's software sees them, at EP_REGS):
//   0x00  HOST_MBOX   the word the host left (read only here)
//   0x08  EP_MBOX     this chip's answer; writing it clears the interrupt
//   0x10  STATUS      bit 0 a host word is waiting, bit 1 the link is up,
//                     bit 2 a link access is in flight
//   0x18  COUNT       doublewords the host has read or written through the BAR
module pcie_ep #(
    parameter logic [63:0] BAR_BASE  = 64'h8000_0000,   // where the BAR lands in this chip's memory
    parameter logic [63:0] BAR_BYTES = 64'h1000_0000    // 256 MB of it
)(
    input  logic        clk,
    input  logic        rst_n,

    // ---- the link, from the other package's root complex ----
    input  logic        lnk_req_i,
    input  logic        lnk_we_i,
    input  logic [31:0] lnk_addr_i,
    input  logic [63:0] lnk_wdata_i,
    input  logic [7:0]  lnk_wmask_i,
    output logic        lnk_ready_o,
    output logic [63:0] lnk_rdata_o,
    input  logic        lnk_up_i,            // the root complex has trained the link

    // ---- fabric master (the BAR window) ----
    output logic        m_req_o,
    output logic        m_we_o,
    output logic        m_line_o,
    output logic [63:0] m_addr_o,
    output logic [63:0] m_wdata_o,
    output logic [7:0]  m_wmask_o,
    input  logic        m_gnt_i,
    input  logic [63:0] m_rdata_i,

    // ---- this chip's own registers ----
    input  logic        io_req_i,
    input  logic        io_we_i,
    input  logic [7:0]  io_addr_i,
    input  logic [63:0] io_wdata_i,
    output logic [63:0] io_rdata_o,

    // ---- interrupt to the harts (PLIC source 3) ----
    output logic        irq_o
);
    logic [63:0] host_mbox, ep_mbox, count;
    logic        host_pending;              // a host word is waiting for an answer

    // A link access to the BAR: hold it on the fabric until the grant, then
    // answer the link for one cycle.
    typedef enum logic [1:0] { L_IDLE, L_MEM, L_ACK } lst_e;
    lst_e        lst;
    logic [63:0] rdata_q;
    logic        reg_access;

    assign reg_access = lnk_addr_i >= BAR_BYTES[31:0];

    // the endpoint's own registers answer at once; memory waits for the fabric
    always_comb begin
        lnk_ready_o = 1'b0;
        lnk_rdata_o = '0;
        if (lnk_req_i && reg_access) begin
            lnk_ready_o = 1'b1;
            case (lnk_addr_i - BAR_BYTES[31:0])
                32'h00:  lnk_rdata_o = host_mbox;
                32'h08:  lnk_rdata_o = ep_mbox;
                32'h10:  lnk_rdata_o = {63'd0, !host_pending};
                default: lnk_rdata_o = '0;
            endcase
        end else if (lst == L_ACK) begin
            lnk_ready_o = 1'b1;
            lnk_rdata_o = rdata_q;
        end
    end

    assign m_req_o   = lst == L_MEM;
    assign m_we_o    = lnk_we_i;
    assign m_line_o  = 1'b0;
    assign m_addr_o  = BAR_BASE + 64'(lnk_addr_i);
    assign m_wdata_o = lnk_wdata_i;
    assign m_wmask_o = lnk_we_i ? lnk_wmask_i : 8'd0;

    assign irq_o = host_pending;

    always_comb begin
        io_rdata_o = '0;
        case (io_addr_i)
            8'h00:   io_rdata_o = host_mbox;
            8'h08:   io_rdata_o = ep_mbox;
            8'h10:   io_rdata_o = {61'd0, lst != L_IDLE, lnk_up_i, host_pending};
            8'h18:   io_rdata_o = count;
            default: io_rdata_o = '0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            host_mbox    <= '0;
            ep_mbox      <= '0;
            count        <= '0;
            host_pending <= 1'b0;
            lst          <= L_IDLE;
            rdata_q      <= '0;
        end else begin
            // the link side
            case (lst)
                L_IDLE: if (lnk_req_i && !reg_access) begin
                    lst <= L_MEM;
                end else if (lnk_req_i && reg_access && lnk_we_i) begin
                    // the host writing the mailbox wakes this chip's harts
                    if ((lnk_addr_i - BAR_BYTES[31:0]) == 32'h00) begin
                        host_mbox    <= lnk_wdata_i;
                        host_pending <= 1'b1;
                    end
                end
                L_MEM: if (m_gnt_i) begin
                    rdata_q <= m_rdata_i;
                    count   <= count + 64'd1;
                    lst     <= L_ACK;
                end
                L_ACK: if (!lnk_req_i) lst <= L_IDLE;   // the host has taken it
                default: lst <= L_IDLE;
            endcase

            // this chip's software answers and clears the interrupt
            if (io_req_i && io_we_i && io_addr_i == 8'h08) begin
                ep_mbox      <= io_wdata_i;
                host_pending <= 1'b0;
            end
        end
    end
endmodule : pcie_ep
