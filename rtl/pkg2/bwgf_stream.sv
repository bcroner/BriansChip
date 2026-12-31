// Read-ahead for the screen.
//
// BWGFGPU's screen reads 8 bytes at a time and holds 32 pixels, about 32
// clocks' worth; memory answers later than that. This block sits between them:
// it fetches the frame in 64-byte lines, LANES at once, up to SLOTS lines
// (16 pixels each) ahead. The screen reads a frame in address order and
// flushes at the start of each vertical blank, which restarts the stream, so a
// frame is always read fresh.
module bwgf_stream #(
    parameter int unsigned LANES = 8,
    parameter int unsigned SLOTS = 16
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // screen side
    input  logic                    flush,
    input  logic                    rd_req,
    input  logic [63:0]             rd_addr,
    output logic                    rd_ready,
    output logic                    rd_valid,
    output logic [63:0]             rd_data,
    // memory side: chip_fabric line reads
    output logic [LANES-1:0]        l_req,
    output logic [LANES-1:0][63:0]  l_addr,
    input  logic [LANES-1:0]        l_gnt,
    input  logic [LANES-1:0][511:0] l_rline
);
    localparam int unsigned SB = $clog2(SLOTS);
    localparam int unsigned LB = (LANES > 1) ? $clog2(LANES) : 1;

    // requests from the screen: it never has more than 15 open
    logic [63:0] q [16];
    logic [3:0]  qr, qw;
    logic [4:0]  qn;
    wire  [63:0] qa = q[qr];
    assign rd_ready = qn < 5'd15;

    logic [SLOTS-1:0]         full;
    logic [SLOTS-1:0][511:0]  data;
    logic [LANES-1:0][SB-1:0] l_slot;
    logic [SB-1:0]            head, tail;
    logic [SB:0]              used;
    logic [57:0]              head_ln, next_ln;
    logic                     active;                // streaming; else waiting for old reads or a first request

    logic          free_any;
    logic [LB-1:0] free_l;
    always_comb begin
        free_any = 1'b0;
        free_l   = '0;
        for (int i = int'(LANES) - 1; i >= 0; i--)
            if (!l_req[i]) begin
                free_any = 1'b1;
                free_l   = LB'(i);
            end
    end
    wire same    = qa[63:6] == head_ln;
    wire start   = active && free_any && used != (SB+1)'(SLOTS);
    wire restart = flush || (active && qn != '0 && !same);
    assign rd_valid = active && !flush && qn != '0 && same && full[head];
    assign rd_data  = data[head][64 * 32'(qa[5:3]) +: 64];
    wire done_ln = rd_valid && qa[5:3] == 3'd7;

    always_ff @(posedge clk) begin
        if (rd_req) q[qw] <= rd_addr;
        for (int i = 0; i < int'(LANES); i++) if (l_req[i] && l_gnt[i]) data[l_slot[i]] <= l_rline[i];
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            qr      <= '0;
            qw      <= '0;
            qn      <= '0;
            full    <= '0;
            l_req   <= '0;
            l_addr  <= '0;
            l_slot  <= '0;
            head    <= '0;
            tail    <= '0;
            used    <= '0;
            head_ln <= '0;
            next_ln <= '0;
            active  <= 1'b0;
        end else begin
            if (flush) begin
                qr <= '0;
                qw <= '0;
                qn <= '0;
            end else begin
                if (rd_req) qw <= qw + 1'b1;
                if (rd_valid) qr <= qr + 1'b1;
                qn <= qn + 5'(rd_req) - 5'(rd_valid);
            end
            for (int i = 0; i < int'(LANES); i++)
                if (l_req[i] && l_gnt[i]) begin
                    l_req[i]        <= 1'b0;
                    full[l_slot[i]] <= 1'b1;
                end
            if (restart) active <= 1'b0;
            else if (!active) begin
                if (l_req == '0 && qn != '0) begin
                    active  <= 1'b1;
                    head_ln <= qa[63:6];
                    next_ln <= qa[63:6];
                    head    <= '0;
                    tail    <= '0;
                    used    <= '0;
                    full    <= '0;
                end
            end else begin
                if (start) begin
                    l_req[free_l]  <= 1'b1;
                    l_addr[free_l] <= {next_ln, 6'd0};
                    l_slot[free_l] <= tail;
                    tail           <= tail + 1'b1;
                    next_ln        <= next_ln + 1'b1;
                end
                if (done_ln) begin
                    full[head] <= 1'b0;
                    head       <= head + 1'b1;
                    head_ln    <= head_ln + 1'b1;
                end
                used <= used + (SB+1)'(start) - (SB+1)'(done_ln);
            end
        end
    end
    wire unused_ok = &{1'b0, qa[2:0]};
endmodule : bwgf_stream
