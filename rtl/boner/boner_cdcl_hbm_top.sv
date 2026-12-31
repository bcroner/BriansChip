
module boner_cdcl_hbm_top #(
    parameter int unsigned CAW       = 28,
    parameter int unsigned MAX_DEPTH = 4096
)(
    input  logic           clk,
    input  logic           rst_n,
    input  logic           solve_start,
    input  logic [11:0]    num_vars,
    input  logic [CAW-1:0] clause_base_addr,
    input  logic [15:0]    clause_num_beats,
    output logic           solve_busy,
    output logic           sat_found,
    output logic           unsat_proven,
    output logic           aborted,
    output logic [31:0]    conflict_count,
    output logic [31:0]    decision_count,
    output logic           hbm_req_valid,
    input  logic           hbm_req_ready,
    output logic [CAW-1:0] hbm_req_addr,
    input  logic           hbm_rsp_valid,
    input  logic [511:0]   hbm_rsp_rdata
);
    logic           seed_we, strm_start, strm_busy, strm_done, strm_contradiction;
    logic [3:0]     seed_bank;
    logic [255:0]   seed_trues, seed_falses;
    logic [CAW-1:0] strm_base_addr;
    logic [15:0]    strm_num_beats, beats_processed;
    logic [1:0]     unused_probe;

    boner_cdcl_dispatcher #(
        .CAW(CAW),
        .MAX_DEPTH(MAX_DEPTH)
    ) u_disp (
        .clk(clk), .rst_n(rst_n),
        .solve_start(solve_start), .num_vars(num_vars),
        .clause_base_addr(clause_base_addr), .clause_num_beats(clause_num_beats),
        .solve_busy(solve_busy), .sat_found(sat_found), .unsat_proven(unsat_proven), .aborted(aborted),
        .conflict_count(conflict_count), .decision_count(decision_count),
        .strm_seed_we(seed_we), .strm_seed_bank(seed_bank),
        .strm_seed_trues(seed_trues), .strm_seed_falses(seed_falses),
        .strm_start(strm_start), .strm_base_addr(strm_base_addr),
        .strm_num_beats(strm_num_beats), .strm_busy(strm_busy),
        .strm_done(strm_done), .strm_contradiction(strm_contradiction)
    );

    boner_hbm_streamer_4k #(
        .CAW(CAW)
    ) u_strm (
        .clk(clk), .rst_n(rst_n),
        .seed_we(seed_we), .seed_bank(seed_bank),
        .seed_trues(seed_trues), .seed_falses(seed_falses),
        .clear_all(1'b0), .assign_we(1'b0), .assign_var(12'd0), .assign_true(1'b0), .assign_false(1'b0),
        .probe_var(12'd0), .probe(unused_probe),
        .start(strm_start), .base_line_addr(strm_base_addr),
        .num_hbm_beats(strm_num_beats),
        .hbm_req_valid(hbm_req_valid), .hbm_req_ready(hbm_req_ready),
        .hbm_req_addr(hbm_req_addr),
        .hbm_rsp_valid(hbm_rsp_valid), .hbm_rsp_rdata(hbm_rsp_rdata),
        .busy(strm_busy), .done(strm_done),
        .contradiction(strm_contradiction), .beats_processed(beats_processed)
    );

    wire _unused_beats = &{1'b0, beats_processed, unused_probe};
endmodule
