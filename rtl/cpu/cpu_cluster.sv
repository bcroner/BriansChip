// BriansChip CPU cluster: NUM_CORES BriansRISCV tiles (core + L1I + L1D), one
// port to the chip fabric.
//
// The tiles take turns on the port (round robin; the granted tile keeps it
// until its transaction completes). Every write the port completes is
// broadcast to all tiles as a store snoop (write-update in the L1Ds,
// invalidate in the L1Is), which keeps the write-through L1Ds coherent. Lines
// written by other bus masters (DMA) arrive as line invalidations.
//
// Atomics (A extension) are performed here: the port stays with the tile
// while the cluster reads the doubleword, computes, and writes it back, so no
// other hart's access can come between. LR reads and sets the hart's
// reservation on the 64-byte line; SC writes only if the reservation holds
// (a write by another hart or by DMA to the line clears it). The tile gets
// the old value (or the SC result) when the atomic completes. Atomics are
// indivisible with respect to the harts; DMA is not held off, so software
// must not have DMA write a line while harts use atomics on it.
module cpu_cluster
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NUM_CORES = 4,
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h10_0000_0000
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // Port to the chip fabric (same protocol as the tile bus)
    output logic                    req_o,
    output logic                    we_o,
    output logic                    line_o,
    output logic [63:0]             addr_o,
    output logic [63:0]             wdata_o,
    output logic [7:0]              wmask_o,
    input  logic                    gnt_i,
    input  logic [63:0]             rdata_i,
    input  logic [511:0]            rline_i,
    // Lines written by other masters
    input  logic                    inval_valid_i,
    input  logic [63:0]             inval_addr_i,
    // Interrupts, one per hart, and the CLINT time
    input  logic [NUM_CORES-1:0]    irq_msip_i,
    input  logic [NUM_CORES-1:0]    irq_mtip_i,
    input  logic [NUM_CORES-1:0]    irq_meip_i,
    input  logic [NUM_CORES-1:0]    irq_seip_i,
    input  logic [63:0]             mtime_i,
    // Telemetry
    output logic [NUM_CORES-1:0]    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o [NUM_CORES],
    output logic [63:0]             minstret_o     [NUM_CORES]
);
    localparam int unsigned CB = (NUM_CORES > 1) ? $clog2(NUM_CORES) : 1;

    logic [NUM_CORES-1:0] t_req, t_we, t_line, t_gnt, t_amo;
    logic [4:0]           t_amo_f5 [NUM_CORES];
    logic [63:0]          t_addr  [NUM_CORES];
    logic [63:0]          t_wdata [NUM_CORES];
    logic [7:0]           t_wmask [NUM_CORES];
    logic [63:0]          t_rdata;
    logic                 snoop_valid;

    genvar c;
    generate
        for (c = 0; c < NUM_CORES; c++) begin : gen_tile
            riscv_soc_tile #(
                .CORE_HART_ID(8'(c)),
                .RAM_BASE    (RAM_BASE),
                .RAM_BYTES   (RAM_BYTES)
            ) u_tile (
                .clk           (clk),
                .rst_n         (rst_n),
                .bus_req_o     (t_req[c]),
                .bus_we_o      (t_we[c]),
                .bus_line_o    (t_line[c]),
                .bus_amo_o     (t_amo[c]),
                .bus_amo_f5_o  (t_amo_f5[c]),
                .bus_addr_o    (t_addr[c]),
                .bus_wdata_o   (t_wdata[c]),
                .bus_wmask_o   (t_wmask[c]),
                .bus_gnt_i     (t_gnt[c]),
                .bus_rdata_i   (t_rdata),
                .bus_rline_i   (rline_i),
                .snoop_valid_i (snoop_valid),
                .snoop_addr_i  (addr_o),
                .snoop_wdata_i (wdata_o),
                .snoop_wmask_i (wmask_o),
                .inval_valid_i (inval_valid_i),
                .inval_addr_i  (inval_addr_i),
                .irq_msip_i    (irq_msip_i[c]),
                .irq_mtip_i    (irq_mtip_i[c]),
                .irq_meip_i    (irq_meip_i[c]),
                .irq_seip_i    (irq_seip_i[c]),
                .mtime_i       (mtime_i),
                .core_stall_o  (core_stall_o[c]),
                .commit_valid_o(commit_valid_o[c]),
                .minstret_o    (minstret_o[c])
            );
        end
    endgenerate

    // ---------------- arbitration ----------------
    logic [CB-1:0] rr, owner, g;
    logic          busy, any;
    logic          f_any;
    logic [CB-1:0] f_g;
    always_comb begin
        f_any = 1'b0;
        f_g   = rr;
        for (int i = NUM_CORES - 1; i >= 0; i--)
            if (t_req[CB'((32'(rr) + 32'(i)) % NUM_CORES)]) begin
                f_any = 1'b1;
                f_g   = CB'((32'(rr) + 32'(i)) % NUM_CORES);
            end
    end
    assign any = busy || f_any;
    assign g   = busy ? owner : f_g;

    // ---------------- atomics ----------------
    typedef enum logic [1:0] { A_IDLE, A_RD, A_WR } astate_e;
    astate_e              ast;
    logic [63:0]          a_old;
    logic [NUM_CORES-1:0] resv_valid;
    logic [57:0]          resv_line [NUM_CORES];

    function automatic logic [63:0] amo_op(input logic [4:0] f5, input logic w,
                                           input logic [63:0] old, input logic [63:0] src);
        logic [63:0] a, b;
        a = w ? {{32{old[31]}}, old[31:0]} : old;
        b = w ? {{32{src[31]}}, src[31:0]} : src;
        case (f5)
            5'b00001: return b;                                        // AMOSWAP
            5'b00000: return a + b;                                    // AMOADD
            5'b00100: return a ^ b;                                    // AMOXOR
            5'b01100: return a & b;                                    // AMOAND
            5'b01000: return a | b;                                    // AMOOR
            5'b10000: return ($signed(a) < $signed(b)) ? a : b;        // AMOMIN
            5'b10100: return ($signed(a) < $signed(b)) ? b : a;        // AMOMAX
            5'b11000: return (a < b) ? a : b;                          // AMOMINU
            default:  return (a < b) ? b : a;                          // AMOMAXU
        endcase
    endfunction

    logic        is_amo, a_w, sc_ok, sc_fail, a_done, a_start_wr;
    logic [5:0]  a_sh;
    logic [63:0] a_src, a_nv, a_old_now, a_result;
    always_comb begin
        is_amo  = any && t_req[g] && t_amo[g];
        a_w     = (t_wmask[g] != 8'hFF);
        a_sh    = {a_w & t_wmask[g][4], 5'd0};                 // the word lane of a .W atomic
        a_src   = t_wdata[g] >> a_sh;
        sc_ok   = resv_valid[g] && resv_line[g] == t_addr[g][63:6];
        a_old_now = a_old >> a_sh;
        a_nv    = (t_amo_f5[g] == AMO_SC) ? a_src : amo_op(t_amo_f5[g], a_w, a_old_now, a_src);
        // what the port does this cycle
        req_o   = any && t_req[g];
        we_o    = t_we[g];
        line_o  = t_line[g];
        addr_o  = t_addr[g];
        wdata_o = t_wdata[g];
        wmask_o = t_wmask[g];
        sc_fail = 1'b0;
        if (is_amo) begin
            line_o = 1'b0;
            if (t_amo_f5[g] == AMO_SC && ast == A_IDLE) begin
                if (sc_ok) begin                               // SC: straight to the write
                    we_o    = 1'b1;
                    wdata_o = a_nv << a_sh;
                end else begin                                 // SC fails: no memory access
                    req_o   = 1'b0;
                    sc_fail = 1'b1;
                end
            end else if (ast == A_WR) begin
                we_o    = 1'b1;
                wdata_o = a_nv << a_sh;
            end else begin                                     // A_IDLE / A_RD: read
                we_o    = 1'b0;
            end
        end
    end

    // completion (depends on the grant; kept apart from the request above)
    always_comb begin
        a_done     = 1'b0;
        a_start_wr = 1'b0;
        a_result   = '0;
        if (is_amo) begin
            if (sc_fail) begin
                a_done   = 1'b1;
                a_result = 64'd1 << a_sh;
            end else if (req_o && gnt_i) begin
                if (we_o) begin
                    a_done   = 1'b1;
                    a_result = (t_amo_f5[g] == AMO_SC) ? 64'd0 : a_old;
                end else if (t_amo_f5[g] == AMO_LR) begin
                    a_done   = 1'b1;
                    a_result = rdata_i;
                end else begin
                    a_start_wr = 1'b1;                         // read done: write next
                end
            end
        end
        t_rdata = (is_amo && a_done) ? a_result : rdata_i;
        snoop_valid = req_o && gnt_i && we_o;
        t_gnt    = '0;
        t_gnt[g] = is_amo ? a_done : (req_o && gnt_i);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr         <= '0;
            owner      <= '0;
            busy       <= 1'b0;
            ast        <= A_IDLE;
            a_old      <= '0;
            resv_valid <= '0;
            for (int h = 0; h < NUM_CORES; h++) resv_line[h] <= '0;
        end else begin
            // arbitration: the tile keeps the port until its transaction (or atomic) completes
            if (|t_gnt) begin
                busy <= 1'b0;
                rr   <= CB'((int'(g) + 1) % NUM_CORES);
            end else if (any && t_req[g]) begin
                busy  <= 1'b1;
                owner <= g;
            end
            // atomic sequencing
            if (a_done) ast <= A_IDLE;
            else if (a_start_wr) begin
                ast   <= A_WR;
                a_old <= rdata_i;
            end else if (is_amo && ast == A_IDLE && req_o && t_amo_f5[g] != AMO_SC) ast <= A_RD;
            // reservations
            if (snoop_valid)
                for (int h = 0; h < NUM_CORES; h++)
                    if (h != int'(g) && resv_line[h] == addr_o[63:6]) resv_valid[h] <= 1'b0;
            if (inval_valid_i)
                for (int h = 0; h < NUM_CORES; h++)
                    if (resv_line[h] == inval_addr_i[63:6]) resv_valid[h] <= 1'b0;
            if (is_amo && a_done) begin
                if (t_amo_f5[g] == AMO_LR) begin
                    resv_valid[g] <= 1'b1;
                    resv_line[g]  <= t_addr[g][63:6];
                end else if (t_amo_f5[g] == AMO_SC) begin
                    resv_valid[g] <= 1'b0;
                end
            end
        end
    end
endmodule : cpu_cluster
