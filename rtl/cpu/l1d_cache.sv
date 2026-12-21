// Per-core L1 data cache: direct-mapped, 64-byte lines, write-through with no
// write-allocate. Coherence is kept by write-update snooping: every store
// performed on the cluster bus (by any core) is broadcast and merged into any
// L1 line holding that address, in the same cycle memory is written. Addresses
// outside RAM (MMIO) bypass the cache.
//
// BriansChip: memory answers after many cycles (HBM), so each bus transaction
// is latched here and requested until bus_gnt_i, even if the core withdraws
// its request (a squashed load). A refill that a store snoop or a line
// invalidation touches while it is in flight is not installed (its data may
// be older than that write); the load simply misses again.
//
// Atomics (LR, SC, AMOs) are never served from the cache: they go to the
// cluster as their own transaction (bus_amo_o), which performs them
// indivisibly and returns the old value (or the SC result) on bus_rdata_i;
// the write reaches this cache through the store snoop like any store.
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module l1d_cache
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned     LINES     = 128,
    parameter logic [63:0]     RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0]     RAM_BYTES = 64'h0080_0000
)(
    input  logic          clk,
    input  logic          rst_n,

    // Core side
    input  logic          req_i,
    input  logic          we_i,
    input  logic [63:0]   addr_i,
    input  logic [1:0]    size_i,
    input  logic [63:0]   wdata_i,
    input  logic          amo_i,
    input  logic [4:0]    amo_f5_i,
    output logic          ready_o,
    output logic [63:0]   rdata_o,      // aligned doubleword containing addr_i

    // Cluster bus
    output logic          bus_req_o,
    output logic          bus_we_o,
    output logic          bus_line_o,   // read a whole 64-byte line
    output logic          bus_amo_o,    // atomic (funct5 in bus_amo_f5_o)
    output logic [4:0]    bus_amo_f5_o,
    output logic [63:0]   bus_addr_o,
    output logic [63:0]   bus_wdata_o,  // byte lanes already positioned
    output logic [7:0]    bus_wmask_o,
    input  logic          bus_gnt_i,
    input  logic [63:0]   bus_rdata_i,
    input  logic [511:0]  bus_rline_i,

    // Store snoop broadcast
    input  logic          snoop_valid_i,
    input  logic [63:0]   snoop_addr_i,
    input  logic [63:0]   snoop_wdata_i,
    input  logic [7:0]    snoop_wmask_i,

    // Line invalidation (another bus master, e.g. DMA, wrote the line)
    input  logic          inval_valid_i,
    input  logic [63:0]   inval_addr_i
);

    localparam int unsigned IB = $clog2(LINES);
    localparam int unsigned TB = 64 - 6 - IB;

    logic [LINES-1:0] valid;
    logic [TB-1:0] tag   [LINES];
    logic [511:0]  data  [LINES];

    wire [IB-1:0] idx       = addr_i[6 +: IB];
    wire [TB-1:0] atag      = addr_i[63 -: TB];
    wire          cacheable = (addr_i >= RAM_BASE) && (addr_i < RAM_BASE + RAM_BYTES);
    wire          hit       = cacheable && valid[idx] && tag[idx] == atag;

    logic [7:0] mask;
    always_comb begin
        case (size_i)
            2'd0:    mask = 8'h01;
            2'd1:    mask = 8'h03;
            2'd2:    mask = 8'h0F;
            default: mask = 8'hFF;
        endcase
        mask = mask << addr_i[2:0];
    end

    // the transaction the core asks for this cycle
    logic        n_req, n_we, n_line, n_amo;
    logic [63:0] n_addr, n_wdata;
    logic [7:0]  n_wmask;
    always_comb begin
        n_req   = 1'b0;
        n_we    = we_i && !amo_i;
        n_line  = 1'b0;
        n_amo   = amo_i;
        n_addr  = {addr_i[63:3], 3'b000};
        n_wdata = wdata_i << {addr_i[2:0], 3'b000};
        n_wmask = mask;
        if (req_i) begin
            if (amo_i) n_req = 1'b1;
            else if (we_i) n_req = 1'b1;
            else if (!hit && cacheable) begin
                n_req  = 1'b1;
                n_line = 1'b1;
                n_addr = {addr_i[63:6], 6'd0};
            end else if (!hit) n_req = 1'b1;     // uncached MMIO read
        end
    end

    // the transaction in flight (latched until granted)
    logic        pend, p_we, p_line, p_poison, p_amo;
    logic [4:0]  p_f5;
    logic [63:0] p_addr, p_wdata;
    logic [7:0]  p_wmask;
    wire         cur_we   = pend ? p_we   : n_we;
    wire         cur_line = pend ? p_line : n_line;
    wire         cur_amo  = pend ? p_amo  : n_amo;
    wire  [63:0] cur_addr = pend ? p_addr : n_addr;
    // the core's request is the one being answered
    wire         same     = req_i && n_req && n_we == cur_we && n_line == cur_line && n_addr == cur_addr &&
                            n_amo == cur_amo && (!n_amo || amo_f5_i == (pend ? p_f5 : amo_f5_i)) &&
                            (!n_we || (n_wdata == (pend ? p_wdata : n_wdata) && n_wmask == (pend ? p_wmask : n_wmask)));

    always_comb begin
        bus_req_o   = pend || n_req;
        bus_we_o    = cur_we;
        bus_line_o  = cur_line;
        bus_amo_o   = cur_amo;
        bus_amo_f5_o = pend ? p_f5 : amo_f5_i;
        bus_addr_o  = cur_addr;
        bus_wdata_o = pend ? p_wdata : n_wdata;
        bus_wmask_o = pend ? p_wmask : n_wmask;
        rdata_o     = data[idx][addr_i[5:3]*64 +: 64];
        ready_o     = 1'b0;
        if (req_i) begin
            if (!we_i && !amo_i && hit) ready_o = 1'b1;
            else if (bus_gnt_i && same && !cur_line) begin
                ready_o = 1'b1;
                if (!we_i || amo_i) rdata_o = bus_rdata_i;
            end
        end
    end

    wire [IB-1:0] ci = cur_addr[6 +: IB];
    wire [TB-1:0] ct = cur_addr[63 -: TB];
    // a write elsewhere touches the line being refilled
    wire touch = (snoop_valid_i && snoop_addr_i[63:6] == cur_addr[63:6]) ||
                 (inval_valid_i && inval_addr_i[63:6] == cur_addr[63:6]);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid    <= '0;
            pend     <= 1'b0;
            p_poison <= 1'b0;
            p_we     <= 1'b0;
            p_line   <= 1'b0;
            p_amo    <= 1'b0;
            p_f5     <= '0;
            p_addr   <= '0;
            p_wdata  <= '0;
            p_wmask  <= '0;
        end else begin
            if (bus_req_o && bus_gnt_i) begin
                pend     <= 1'b0;
                p_poison <= 1'b0;
                if (cur_line && !cur_we && !(pend && p_poison) && !touch) begin
                    valid[ci] <= 1'b1;
                    tag[ci]   <= ct;
                    data[ci]  <= bus_rline_i;
                end
            end else if (bus_req_o) begin
                if (!pend) begin
                    pend    <= 1'b1;
                    p_we    <= n_we;
                    p_line  <= n_line;
                    p_amo   <= n_amo;
                    p_f5    <= amo_f5_i;
                    p_addr  <= n_addr;
                    p_wdata <= n_wdata;
                    p_wmask <= n_wmask;
                end
                if (touch) p_poison <= 1'b1;
            end
            if (snoop_valid_i) begin
                logic [IB-1:0] si;
                si = snoop_addr_i[6 +: IB];
                if (valid[si] && tag[si] == snoop_addr_i[63 -: TB])
                    for (int b = 0; b < 8; b++)
                        if (snoop_wmask_i[b])
                            data[si][snoop_addr_i[5:3]*64 + b*8 +: 8] <= snoop_wdata_i[b*8 +: 8];
            end
            if (inval_valid_i && valid[inval_addr_i[6 +: IB]] && tag[inval_addr_i[6 +: IB]] == inval_addr_i[63 -: TB])
                valid[inval_addr_i[6 +: IB]] <= 1'b0;
        end
    end

endmodule : l1d_cache
/* verilator lint_on UNUSEDSIGNAL */
