
// BriansBonerCores v2.2.0: Hardware CDCL Decision-Tree & Backjump Dispatcher
// Drives boner_hbm_streamer_4k across up to 4,096 variables with autonomous
// hardware branching, conflict backjumping, and UNSAT exhaustion detection.
module boner_cdcl_dispatcher #(
    parameter int unsigned CAW       = 28,
    parameter int unsigned MAX_DEPTH = 4096
)(
    input  logic           clk,
    input  logic           rst_n,
    // Control Interface
    input  logic           solve_start,
    input  logic [11:0]    num_vars,         // Highest variable index to assign (e.g. 2..4095)
    input  logic [CAW-1:0] clause_base_addr,
    input  logic [15:0]    clause_num_beats,
    output logic           solve_busy,
    output logic           sat_found,
    output logic           unsat_proven,
    output logic           aborted,          // decision stack full: neither SAT nor UNSAT shown
    output logic [31:0]    conflict_count,
    output logic [31:0]    decision_count,
    // Interface to boner_hbm_streamer_4k
    output logic           strm_seed_we,
    output logic [3:0]     strm_seed_bank,
    output logic [255:0]   strm_seed_trues,
    output logic [255:0]   strm_seed_falses,
    output logic           strm_start,
    output logic [CAW-1:0] strm_base_addr,
    output logic [15:0]    strm_num_beats,
    input  logic           strm_busy,
    input  logic           strm_done,
    input  logic           strm_contradiction
);
    typedef enum logic [2:0] {
        ST_IDLE       = 3'd0,
        ST_SEED_LOAD  = 3'd1,
        ST_LAUNCH     = 3'd2,
        ST_WAIT_STRM  = 3'd3,
        ST_EVAL       = 3'd4,
        ST_BACKJUMP   = 3'd5,
        ST_DONE       = 3'd6
    } state_t;

    state_t state;

    // 4,096-variable local assignment state (16 banks x 256 bits)
    logic [255:0] trues_mem  [0:15];
    logic [255:0] falses_mem [0:15];

    // Hardware Decision Stack
    logic [11:0] stack_var    [0:MAX_DEPTH-1];
    logic        stack_phase  [0:MAX_DEPTH-1];
    logic        stack_flipped[0:MAX_DEPTH-1];
    logic [$clog2(MAX_DEPTH):0] sp;

    logic [3:0]  bank_idx;
    logic [11:0] cur_var;
    logic        quit;            // stopped during a clause pass: give up when it ends

    assign solve_busy     = (state != ST_IDLE) && (state != ST_DONE);
    assign strm_base_addr = clause_base_addr;
    assign strm_num_beats = clause_num_beats;

    // Hierarchical 16-bank x 256-bit priority encoder for next unassigned variable >= 2
    logic [15:0] bank_has_free;
    logic [7:0]  bank_first_free [0:15];
    always_comb begin
        for (int b = 0; b < 16; b++) begin
            logic [255:0] free_bits;
            free_bits = ~(trues_mem[b] | falses_mem[b]);
            if (b == 0) free_bits[1:0] = 2'b00; // variables 0 and 1 are reserved constants
            bank_has_free[b]   = 1'b0;
            bank_first_free[b] = 8'd0;
            for (int i = 0; i < 256; i++) begin
                if (!bank_has_free[b] && free_bits[i] && ({4'(b), 8'(i)} <= num_vars)) begin
                    bank_has_free[b]   = 1'b1;
                    bank_first_free[b] = 8'(i);
                end
            end
        end
    end

    logic        found_unassigned;
    logic [11:0] next_unassigned_var;
    always_comb begin
        found_unassigned    = 1'b0;
        next_unassigned_var = 12'd2;
        for (int b = 0; b < 16; b++) begin
            if (!found_unassigned && bank_has_free[b]) begin
                found_unassigned    = 1'b1;
                next_unassigned_var = {4'(b), bank_first_free[b]};
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= ST_IDLE;
            sp             <= '0;
            bank_idx       <= 4'd0;
            cur_var        <= 12'd2;
            strm_seed_we   <= 1'b0;
            strm_seed_bank <= 4'd0;
            strm_seed_trues  <= 256'd0;
            strm_seed_falses <= 256'd0;
            strm_start     <= 1'b0;
            sat_found      <= 1'b0;
            unsat_proven   <= 1'b0;
            aborted        <= 1'b0;
            quit           <= 1'b0;
            conflict_count <= 32'd0;
            decision_count <= 32'd0;
            for (int b = 0; b < 16; b++) begin
                trues_mem[b]  <= 256'd0;
                falses_mem[b] <= 256'd0;
            end
        end else begin
            strm_seed_we <= 1'b0;
            strm_start   <= 1'b0;

            if (state == ST_IDLE) quit <= 1'b0;
            else if (!solve_start) quit <= 1'b1;

            if ((!solve_start || quit) && (state == ST_SEED_LOAD || state == ST_LAUNCH ||
                                 state == ST_EVAL || state == ST_BACKJUMP)) begin
                // stop: give the search up (a clause pass in flight ends first)
                state <= ST_IDLE;
            end else case (state)
                ST_IDLE: begin
                    if (solve_start) begin
                        sat_found      <= 1'b0;
                        unsat_proven   <= 1'b0;
                        aborted        <= 1'b0;
                        conflict_count <= 32'd0;
                        decision_count <= 32'd1;
                        sp             <= '0;
                        for (int b = 0; b < 16; b++) begin
                            trues_mem[b]  <= 256'd0;
                            falses_mem[b] <= 256'd0;
                        end
                        // Initial branch: assign variable 2 = TRUE (1)
                        trues_mem[0]     <= 256'd4;
                        stack_var[0]     <= 12'd2;
                        stack_phase[0]   <= 1'b1;
                        stack_flipped[0] <= 1'b0;
                        sp               <= 1;
                        bank_idx         <= 4'd0;
                        state            <= ST_SEED_LOAD;
                    end
                end

                ST_SEED_LOAD: begin
                    strm_seed_we     <= 1'b1;
                    strm_seed_bank   <= bank_idx;
                    strm_seed_trues  <= trues_mem[bank_idx];
                    strm_seed_falses <= falses_mem[bank_idx];
                    if (bank_idx == 4'd15) begin
                        state <= ST_LAUNCH;
                    end else begin
                        bank_idx <= bank_idx + 4'd1;
                    end
                end

                ST_LAUNCH: begin
                    strm_start <= 1'b1;
                    state      <= ST_WAIT_STRM;
                end

                ST_WAIT_STRM: begin
                    if (!strm_start && strm_done && !strm_busy) begin
                        state <= ST_EVAL;
                    end
                end

                ST_EVAL: begin
                    if (strm_contradiction) begin
                        conflict_count <= conflict_count + 32'd1;
                        state          <= ST_BACKJUMP;
                    end else if (!found_unassigned) begin
                        sat_found <= 1'b1;
                        state     <= ST_DONE;
                    end else if (sp < MAX_DEPTH[$clog2(MAX_DEPTH):0]) begin
                        // Push next decision onto stack (try TRUE first)
                        cur_var                                      <= next_unassigned_var;
                        trues_mem[next_unassigned_var[11:8]] <= trues_mem[next_unassigned_var[11:8]] | (256'd1 << next_unassigned_var[7:0]);
                        stack_var[sp[$clog2(MAX_DEPTH)-1:0]]         <= next_unassigned_var;
                        stack_phase[sp[$clog2(MAX_DEPTH)-1:0]]       <= 1'b1;
                        stack_flipped[sp[$clog2(MAX_DEPTH)-1:0]]     <= 1'b0;
                        sp                                           <= sp + 1;
                        decision_count                               <= decision_count + 32'd1;
                        bank_idx                                     <= 4'd0;
                        state                                        <= ST_SEED_LOAD;
                    end else begin
                        // out of decision levels before every variable is
                        // assigned: no answer (this used to report SAT)
                        aborted <= 1'b1;
                        state   <= ST_DONE;
                    end
                end

                ST_BACKJUMP: begin
                    if (sp == 0) begin
                        unsat_proven <= 1'b1;
                        state        <= ST_DONE;
                    end else begin
                        automatic logic [$clog2(MAX_DEPTH)-1:0] top = sp[$clog2(MAX_DEPTH)-1:0] - 1;
                        automatic logic [11:0] v = stack_var[top];
                        if (!stack_flipped[top]) begin
                            // Flip branch phase at current decision level
                            automatic logic next_p = ~stack_phase[top];
                            automatic logic [255:0] bit_mask = (256'd1 << v[7:0]);
                            trues_mem[v[11:8]]  <= next_p ? (trues_mem[v[11:8]] | bit_mask)  : (trues_mem[v[11:8]] & ~bit_mask);
                            falses_mem[v[11:8]] <= next_p ? (falses_mem[v[11:8]] & ~bit_mask) : (falses_mem[v[11:8]] | bit_mask);
                            stack_phase[top]            <= next_p;
                            stack_flipped[top]          <= 1'b1;
                            decision_count              <= decision_count + 32'd1;
                            bank_idx                    <= 4'd0;
                            state                       <= ST_SEED_LOAD;
                        end else begin
                            // Both phases exhausted at this level: unassign and pop stack
                            automatic logic [255:0] clr_mask = ~(256'd1 << v[7:0]);
                            trues_mem[v[11:8]]  <= trues_mem[v[11:8]] & clr_mask;
                            falses_mem[v[11:8]] <= falses_mem[v[11:8]] & clr_mask;
                            sp                          <= sp - 1;
                        end
                    end
                end

                ST_DONE: begin
                    if (!solve_start) begin
                        // stop: the result flags go back to 0 (the counters stay),
                        // so the next solve's flags cannot be read stale
                        sat_found    <= 1'b0;
                        unsat_proven <= 1'b0;
                        aborted      <= 1'b0;
                        state <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

    wire _unused_cur_var = &{1'b0, cur_var};
endmodule
