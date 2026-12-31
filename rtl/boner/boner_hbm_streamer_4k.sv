// BriansBonerCores v2.0.0: 512-Bit SIMD 4,096-Variable getfactors HBM3 Clause Streamer
// Evaluates 16 packed 12-bit-variable 2SAT implication edges per 512-bit HBM3 beat
module boner_hbm_streamer_4k #(
    parameter int unsigned CAW = 28
)(
    input  logic           clk,
    input  logic           rst_n,
    input  logic           seed_we,
    input  logic [3:0]     seed_bank,
    input  logic [255:0]   seed_trues,
    input  logic [255:0]   seed_falses,
    // single-variable access for software (brians_chip registers 0xA0/0xA4):
    // set a variable's true/false bits, or clear every variable; probe one
    input  logic           clear_all,
    input  logic           assign_we,
    input  logic [11:0]    assign_var,
    input  logic           assign_true,
    input  logic           assign_false,
    input  logic [11:0]    probe_var,
    output logic [1:0]     probe,            // {false, true}
    input  logic           start,
    input  logic [CAW-1:0] base_line_addr,
    input  logic [15:0]    num_hbm_beats,
    output logic           hbm_req_valid,
    input  logic           hbm_req_ready,
    output logic [CAW-1:0] hbm_req_addr,
    input  logic           hbm_rsp_valid,
    input  logic [511:0]   hbm_rsp_rdata,
    output logic           busy,
    output logic           done,
    output logic           contradiction,
    output logic [15:0]    beats_processed
);
    logic [255:0] trues_bank  [0:15];
    logic [255:0] falses_bank [0:15];
    logic [15:0]  req_sent;
    logic [255:0] next_trues  [0:15];
    logic [255:0] next_falses [0:15];

    always_comb begin
        for (int b = 0; b < 16; b++) begin
            next_trues[b]  = trues_bank[b];
            next_falses[b] = falses_bank[b];
        end
        for (int lane = 0; lane < 16; lane++) begin
            logic [11:0] src_v, dst_v;
            logic        src_t, dst_t, active;
            src_v  = hbm_rsp_rdata[lane*32 +: 12];
            src_t  = hbm_rsp_rdata[lane*32 + 12];
            dst_v  = hbm_rsp_rdata[lane*32 + 16 +: 12];
            dst_t  = hbm_rsp_rdata[lane*32 + 28];
            active = (src_v >= 12'd2) && (dst_v >= 12'd2) &&
                     (src_t ? trues_bank[src_v[11:8]][src_v[7:0]]
                            : falses_bank[src_v[11:8]][src_v[7:0]]);
            if (active) begin
                if (dst_t) next_trues[dst_v[11:8]][dst_v[7:0]]  = 1'b1;
                else       next_falses[dst_v[11:8]][dst_v[7:0]] = 1'b1;
            end
        end
    end

    logic [15:0] bank_conflict;
    always_comb begin
        for (int b = 0; b < 16; b++)
            bank_conflict[b] = |(trues_bank[b] & falses_bank[b]);
    end
    assign contradiction = |bank_conflict;
    assign probe = {falses_bank[probe_var[11:8]][probe_var[7:0]], trues_bank[probe_var[11:8]][probe_var[7:0]]};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int b = 0; b < 16; b++) begin
                trues_bank[b]  <= 256'd0;
                falses_bank[b] <= 256'd0;
            end
            busy <= 1'b0; done <= 1'b0;
            hbm_req_valid <= 1'b0; hbm_req_addr <= '0;
            req_sent <= 16'd0; beats_processed <= 16'd0;
        end else begin
            if (seed_we) begin
                trues_bank[seed_bank]  <= seed_trues;
                falses_bank[seed_bank] <= seed_falses;
            end
            if (clear_all) begin
                for (int b = 0; b < 16; b++) begin
                    trues_bank[b]  <= 256'd0;
                    falses_bank[b] <= 256'd0;
                end
            end else if (assign_we) begin
                trues_bank[assign_var[11:8]][assign_var[7:0]]  <= assign_true;
                falses_bank[assign_var[11:8]][assign_var[7:0]] <= assign_false;
            end
            if (start && !busy) begin
                // a run of no beats is done at once (no answer would ever end it)
                busy <= (num_hbm_beats != 16'd0); done <= (num_hbm_beats == 16'd0);
                req_sent <= 16'd0; beats_processed <= 16'd0;
                hbm_req_valid <= (num_hbm_beats != 16'd0);
                hbm_req_addr  <= base_line_addr;
            end else if (busy) begin
                if (hbm_req_valid && hbm_req_ready) begin
                    if (req_sent + 16'd1 < num_hbm_beats) begin
                        req_sent     <= req_sent + 16'd1;
                        hbm_req_addr <= hbm_req_addr + CAW'(1);
                    end else begin
                        hbm_req_valid <= 1'b0;
                    end
                end
                if (hbm_rsp_valid) begin
                    for (int b = 0; b < 16; b++) begin
                        trues_bank[b]  <= next_trues[b];
                        falses_bank[b] <= next_falses[b];
                    end
                    beats_processed <= beats_processed + 16'd1;
                    if (beats_processed + 16'd1 == num_hbm_beats) begin
                        busy <= 1'b0; done <= 1'b1;
                    end
                end
            end
        end
    end
endmodule
