// One BriansChip GPU DMA channel.
//
// Load mode (mode 0): streams COUNT configuration writes from memory at SRC
// into group GROUP's configuration bus, one per cycle. Each is 8 bytes, little
// endian: bits [31:0] the group's configuration address, [63:32] the data
// (the pairs the BriansArch group compiler produces). LANES fabric ports keep
// up to LANES lines in flight; lines are used in order.
//
// Readback mode (mode 1): reads COUNT 32-bit words from group GROUP's read
// bus, at RD_ADDR, RD_ADDR+1, ... RUN words at a time, adding STRIDE between
// runs (for example 8 gate-result words per unit, one unit per 0x10000), and
// writes them to memory at DST, 16 words per 64-byte line.
//
// The channel claims the group before it starts (own_req/own_gnt) and
// releases it when done.
module gpu_dma #(
    parameter int unsigned LANES = 4,          // a power of 2
    parameter int unsigned GB    = 8          // group-number width
)(
    input  logic                  clk,
    input  logic                  rst_n,
    // start (one cycle) with the descriptor
    input  logic                  start,
    input  logic                  mode,
    input  logic [63:0]           src,
    input  logic [63:0]           dst,
    input  logic [31:0]           count,
    input  logic [GB-1:0]         group,
    input  logic [15:0]           pid,
    input  logic [31:0]           rd_addr,
    input  logic [31:0]           run,
    input  logic [31:0]           stride,
    output logic                  busy,
    output logic                  done_pulse,
    // group ownership
    output logic                  own_req,
    input  logic                  own_gnt,
    output logic [GB-1:0]         grp,
    // the owned group's buses
    output logic                  cfg_we,
    output logic [31:0]           cfg_addr,
    output logic [31:0]           cfg_data,
    output logic [15:0]           cfg_pid,
    output logic                  rd_en,
    output logic [31:0]           rd_addr_o,
    input  logic [31:0]           rd_data,
    // fabric lanes
    output logic [LANES-1:0]        l_req,
    output logic [LANES-1:0]        l_we,
    output logic [LANES-1:0]        l_line,
    output logic [LANES-1:0][63:0]  l_addr,
    output logic [LANES-1:0][511:0] l_wline,
    output logic [LANES-1:0][63:0]  l_lmask,
    input  logic [LANES-1:0]        l_gnt,
    input  logic [LANES-1:0][511:0] l_rline
);
    localparam int unsigned LB = (LANES > 1) ? $clog2(LANES) : 1;
    typedef enum logic [1:0] { IDLE, CLAIM, LOAD, BACK } st_e;
    st_e st;

    logic        r_mode;
    logic [63:0] r_src, r_dst;
    logic [31:0] r_count, r_rd, r_run, r_stride;
    logic [15:0] r_pid;
    logic [GB-1:0] r_grp;
    assign grp     = r_grp;
    assign busy    = st != IDLE;
    assign own_req = st == CLAIM;
    assign cfg_pid = r_pid;

    // ---------------- load mode ----------------
    logic [31:0]             nlines;          // lines to read
    logic [LANES-1:0]        b_full;
    logic [LANES-1:0][511:0] b_line;
    logic [LANES-1:0][31:0]  b_next;          // next line index each lane fetches
    logic [31:0]             ci;              // line being consumed
    logic [2:0]              pi;              // pair within it
    logic [31:0]             done_pairs;
    wire  [LB-1:0]           cl = LB'(ci);
    wire                     use_pair = st == LOAD && b_full[cl] && done_pairs < r_count;
    wire  [63:0]             pair = b_line[cl][64 * 32'(pi) +: 64];

    assign cfg_we   = use_pair;
    assign cfg_addr = pair[31:0];
    assign cfg_data = pair[63:32];

    // ---------------- readback mode ----------------
    logic [31:0]  words;                      // words read so far
    logic [31:0]  in_run;
    logic [31:0]  ra;
    logic [511:0] acc;
    logic [15:0]  accm;                       // words present in acc
    logic         wpend;                      // a line write waits for its grant
    logic [63:0]  waddr;
    assign rd_en     = st == BACK && !wpend && words < r_count;
    assign rd_addr_o = ra;

    always_comb
        for (int j = 0; j < int'(LANES); j++) begin
            l_we[j]    = 1'b0;
            l_line[j]  = 1'b1;
            l_addr[j]  = r_src + 64'(b_next[j]) * 64;
            l_wline[j] = acc;
            l_lmask[j] = '0;
            for (int k = 0; k < 16; k++) l_lmask[j][4*k +: 4] = {4{accm[k]}};
            l_req[j]   = st == LOAD && !b_full[j] && b_next[j] < nlines;
            if (j == 0 && st == BACK) begin
                l_we[j]   = 1'b1;
                l_addr[j] = waddr;
                l_req[j]  = wpend;
            end
        end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= IDLE;
            done_pulse <= 1'b0;
            r_mode <= 1'b0; r_src <= '0; r_dst <= '0; r_count <= '0; r_rd <= '0; r_run <= 32'd1; r_stride <= '0;
            r_pid <= '0; r_grp <= '0;
            nlines <= '0; b_full <= '0; b_line <= '0; b_next <= '0; ci <= '0; pi <= '0; done_pairs <= '0;
            words <= '0; in_run <= '0; ra <= '0; acc <= '0; accm <= '0; wpend <= 1'b0; waddr <= '0;
        end else begin
            done_pulse <= 1'b0;
            case (st)
                IDLE: if (start) begin
                    r_mode <= mode; r_src <= src; r_dst <= dst; r_count <= count; r_rd <= rd_addr;
                    r_run <= (run == 0) ? 32'd1 : run; r_stride <= stride; r_pid <= pid; r_grp <= group;
                    st <= CLAIM;
                end
                CLAIM: if (own_gnt) begin
                    nlines <= (r_count + 32'd7) >> 3;
                    b_full <= '0;
                    for (int j = 0; j < int'(LANES); j++) b_next[j] <= 32'(j);
                    ci <= '0; pi <= '0; done_pairs <= '0;
                    words <= '0; in_run <= '0; ra <= r_rd; accm <= '0; wpend <= 1'b0; waddr <= r_dst;
                    if (r_count == 0) begin
                        st <= IDLE;
                        done_pulse <= 1'b1;
                    end else st <= r_mode ? BACK : LOAD;
                end
                LOAD: begin
                    for (int j = 0; j < int'(LANES); j++)
                        if (l_req[j] && l_gnt[j]) begin
                            b_full[j] <= 1'b1;
                            b_line[j] <= l_rline[j];
                        end
                    if (use_pair) begin
                        done_pairs <= done_pairs + 1;
                        pi <= pi + 3'd1;
                        if (pi == 3'd7 || done_pairs + 1 == r_count) begin
                            b_full[cl] <= 1'b0;
                            b_next[cl] <= b_next[cl] + 32'(LANES);
                            ci <= ci + 1;
                            pi <= '0;
                        end
                        if (done_pairs + 1 == r_count) begin
                            st <= IDLE;
                            done_pulse <= 1'b1;
                        end
                    end
                end
                BACK: begin
                    if (wpend) begin
                        if (l_gnt[0]) begin
                            wpend <= 1'b0;
                            accm  <= '0;
                            waddr <= waddr + 64'd64;
                            if (words == r_count) begin
                                st <= IDLE;
                                done_pulse <= 1'b1;
                            end
                        end
                    end else if (rd_en) begin
                        logic [3:0] slot;
                        slot = words[3:0];
                        acc[32 * 32'(slot) +: 32] <= rd_data;
                        accm[slot] <= 1'b1;
                        words <= words + 1;
                        if (slot == 4'd15 || words + 1 == r_count) wpend <= 1'b1;
                        if (in_run + 1 == r_run) begin
                            in_run <= '0;
                            ra <= ra - (r_run - 1) + r_stride;
                        end else begin
                            in_run <= in_run + 1;
                            ra <= ra + 1;
                        end
                    end
                end
                default: st <= IDLE;
            endcase
        end
    end
endmodule : gpu_dma
