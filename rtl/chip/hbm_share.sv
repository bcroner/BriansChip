// One HBM pseudo-channel shared by the fabric and the two 3SAT accelerator
// readers (the clause streamer and the search engine).
//
// Requests are taken round robin into a one-entry output register, so a
// request on the HBM port never changes or goes away before it is accepted.
// Each reader's requests carry a tag of their own (above the fabric's master
// numbers), and an answer goes only to the requester its tag names: the
// readers can run while the CPU and the DMA lanes use the channel.
//
// e_flush: the search engine is held in reset. Answers to requests it made
// before are dropped, and it gets no new request in until all have come back.
module hbm_share #(
    parameter int unsigned CAW   = 32,
    parameter int unsigned TW    = 4,
    parameter int unsigned S_TAG = 9,       // tag of the clause streamer
    parameter int unsigned E_TAG = 10       // tag of the search engine
)(
    input  logic           clk,
    input  logic           rst_n,
    // fabric queue
    input  logic           f_valid,
    output logic           f_ready,
    input  logic           f_we,
    input  logic [CAW-1:0] f_addr,
    input  logic [511:0]   f_wdata,
    input  logic [63:0]    f_wmask,
    input  logic [TW-1:0]  f_tag,
    output logic           f_rsp_valid,
    // clause streamer (reads only)
    input  logic           s_valid,
    output logic           s_ready,
    input  logic [CAW-1:0] s_addr,
    output logic           s_rsp_valid,
    // search engine (reads only)
    input  logic           e_valid,
    output logic           e_ready,
    input  logic [CAW-1:0] e_addr,
    output logic           e_rsp_valid,
    input  logic           e_flush,
    // HBM port
    output logic           hbm_valid,
    input  logic           hbm_ready,
    output logic           hbm_we,
    output logic [CAW-1:0] hbm_addr,
    output logic [511:0]   hbm_wdata,
    output logic [63:0]    hbm_wmask,
    output logic [TW-1:0]  hbm_tag,
    input  logic           rsp_valid,
    input  logic [TW-1:0]  rsp_tag
);
    logic [15:0] e_out;       // engine requests taken and not answered
    logic        e_stale;

    wire can  = !hbm_valid || hbm_ready;
    wire e_ok = e_valid && !e_flush && !e_stale && e_out != 16'hFFFF;

    // round robin: the requester after the last one served goes first
    logic [1:0] last;         // 0 fabric, 1 streamer, 2 engine
    logic [2:0] req, gnt;
    assign req = {e_ok, s_valid, f_valid};
    always_comb begin
        gnt = 3'b000;
        case (last)
            2'd0:    gnt = req[1] ? 3'b010 : req[2] ? 3'b100 : req[0] ? 3'b001 : 3'b000;
            2'd1:    gnt = req[2] ? 3'b100 : req[0] ? 3'b001 : req[1] ? 3'b010 : 3'b000;
            default: gnt = req[0] ? 3'b001 : req[1] ? 3'b010 : req[2] ? 3'b100 : 3'b000;
        endcase
        if (!can) gnt = 3'b000;
    end
    assign {e_ready, s_ready, f_ready} = gnt;

    wire s_ans = rsp_valid && rsp_tag == TW'(S_TAG);
    wire e_ans = rsp_valid && rsp_tag == TW'(E_TAG);
    assign s_rsp_valid = s_ans;
    assign e_rsp_valid = e_ans && !e_flush && !e_stale;
    assign f_rsp_valid = rsp_valid && !s_ans && !e_ans;

    always_ff @(posedge clk) begin
        if (can) begin
            hbm_we    <= gnt[0] && f_we;
            hbm_addr  <= gnt[1] ? s_addr : gnt[2] ? e_addr : f_addr;
            hbm_wdata <= f_wdata;
            hbm_wmask <= f_wmask;
            hbm_tag   <= gnt[1] ? TW'(S_TAG) : gnt[2] ? TW'(E_TAG) : f_tag;
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hbm_valid <= 1'b0;
            last      <= 2'd2;
            e_out     <= '0;
            e_stale   <= 1'b0;
        end else begin
            if (can) hbm_valid <= |gnt;
            if (|gnt) last <= gnt[1] ? 2'd1 : gnt[2] ? 2'd2 : 2'd0;
            e_out <= e_out + 16'(gnt[2]) - 16'(e_ans);
            if (e_flush)           e_stale <= 1'b1;
            else if (e_out == '0)  e_stale <= 1'b0;
        end
    end
endmodule : hbm_share
