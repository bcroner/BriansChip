// BriansChip L1 instruction cache: direct-mapped, 64-byte lines.
//
// Fetch side: the words from fetch_addr_i to the end of its line (at most
// DECODE_WIDTH of them), combinationally, with ready_o = hit. On a miss the
// line is requested on the tile bus (held until granted) and installed when it
// arrives; fetch retries. Every address is cacheable (the boot ROM too).
//
// Coherence: a store snoop or a line invalidation to a cached line removes
// it, and a refill that such a write touches while in flight is not installed.
// So code written by a store (or by DMA) is fetched fresh afterwards.
/* verilator lint_off UNUSEDSIGNAL */   // low address bits of the line-granular inputs
module l1i_cache
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned LINES = 512          // 32 KB
)(
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic [XLEN-1:0]         fetch_addr_i,
    output logic [31:0]             rdata_o  [DECODE_WIDTH],
    output logic                    ready_o,
    output logic [$clog2(DECODE_WIDTH+1)-1:0] count_o,

    output logic                    bus_req_o,
    output logic [63:0]             bus_addr_o,
    input  logic                    bus_gnt_i,
    input  logic [511:0]            bus_rline_i,

    input  logic                    snoop_valid_i,
    input  logic [63:0]             snoop_addr_i,
    input  logic                    inval_valid_i,
    input  logic [63:0]             inval_addr_i
);
    localparam int unsigned IB = $clog2(LINES);
    localparam int unsigned TB = 64 - 6 - IB;
    localparam int unsigned CW = $clog2(DECODE_WIDTH + 1);

    logic [LINES-1:0] valid;
    logic [TB-1:0]    tag  [LINES];
    logic [511:0]     data [LINES];

    wire [IB-1:0] idx = fetch_addr_i[6 +: IB];
    wire [TB-1:0] atg = fetch_addr_i[63 -: TB];
    wire          hit = valid[idx] && tag[idx] == atg;

    always_comb begin
        int unsigned w0, left;
        w0   = 32'(fetch_addr_i[5:2]);          // first 32-bit word in the line
        left = 16 - w0;
        count_o = CW'(left < DECODE_WIDTH ? left : DECODE_WIDTH);
        for (int i = 0; i < int'(DECODE_WIDTH); i++)
            rdata_o[i] = (w0 + 32'(i) < 16) ? data[idx][(w0 + 32'(i)) * 32 +: 32] : 32'h0000_0013;   // nop past the line
    end
    assign ready_o = hit;

    // refill in flight
    logic        pend, poison;
    logic [63:0] p_addr;
    wire  [63:0] miss_addr = {fetch_addr_i[63:6], 6'd0};
    assign bus_req_o  = pend || !hit;
    assign bus_addr_o = pend ? p_addr : miss_addr;
    wire touch = (snoop_valid_i && snoop_addr_i[63:6] == bus_addr_o[63:6]) ||
                 (inval_valid_i && inval_addr_i[63:6] == bus_addr_o[63:6]);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid  <= '0;
            pend   <= 1'b0;
            poison <= 1'b0;
            p_addr <= '0;
        end else begin
            if (bus_req_o && bus_gnt_i) begin
                pend   <= 1'b0;
                poison <= 1'b0;
                if (!(pend && poison) && !touch) begin
                    valid[bus_addr_o[6 +: IB]] <= 1'b1;
                    tag[bus_addr_o[6 +: IB]]   <= bus_addr_o[63 -: TB];
                    data[bus_addr_o[6 +: IB]]  <= bus_rline_i;
                end
            end else if (bus_req_o) begin
                if (!pend) begin
                    pend   <= 1'b1;
                    p_addr <= miss_addr;
                end
                if (touch) poison <= 1'b1;
            end
            if (snoop_valid_i && valid[snoop_addr_i[6 +: IB]] && tag[snoop_addr_i[6 +: IB]] == snoop_addr_i[63 -: TB])
                valid[snoop_addr_i[6 +: IB]] <= 1'b0;
            if (inval_valid_i && valid[inval_addr_i[6 +: IB]] && tag[inval_addr_i[6 +: IB]] == inval_addr_i[63 -: TB])
                valid[inval_addr_i[6 +: IB]] <= 1'b0;
        end
    end
endmodule : l1i_cache
/* verilator lint_on UNUSEDSIGNAL */
