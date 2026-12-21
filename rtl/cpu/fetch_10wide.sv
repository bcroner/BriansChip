// Fetch stage: reads up to DECODE_WIDTH sequential instructions per cycle,
// ends the bundle at the first control-transfer instruction and predicts it
// (TAGE for conditional branches, exact targets for JAL, a return-address
// stack for returns). The bundle is held in the fetch buffer until the
// rename stage accepts it.
//
// BriansChip: the instruction memory is a cache. imem_ready_i says the words
// at imem_addr_o are present; imem_count_i (1..DECODE_WIDTH) how many of them
// (a bundle ends where the cache line ends). Not ready: the stage fetches
// nothing this cycle and keeps its pc.
module fetch_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic                    flush_i,
    input  logic [XLEN-1:0]         redirect_pc_i,
    input  logic                    accept_i,        // rename consumed the fetch buffer

    // Instruction memory port (DECODE_WIDTH words starting at imem_addr_o)
    output logic [XLEN-1:0]         imem_addr_o,
    input  logic [31:0]             imem_rdata_i    [DECODE_WIDTH],
    input  logic                    imem_ready_i,
    input  logic [$clog2(DECODE_WIDTH+1)-1:0] imem_count_i,

    // Branch predictor
    output logic [XLEN-1:0]         bp_pc_o,
    input  logic                    bp_taken_i,
    output logic                    bp_spec_valid_o,
    output logic                    bp_spec_taken_o,

    // Fetch buffer
    output logic [DECODE_WIDTH-1:0] fb_valid_o,
    output logic [XLEN-1:0]         fb_pc_o         [DECODE_WIDTH],
    output logic [31:0]             fb_inst_o       [DECODE_WIDTH],
    output logic [DECODE_WIDTH-1:0] fb_pred_taken_o,
    output logic [XLEN-1:0]         fb_pred_npc_o   [DECODE_WIDTH]
);

    localparam int unsigned RAS_DEPTH = 8;

    logic [XLEN-1:0] pc;
    logic [XLEN-1:0] ras [RAS_DEPTH];
    logic [2:0]      ras_sp;

    // Bundle formation
    logic [DECODE_WIDTH-1:0] b_valid;
    logic [DECODE_WIDTH-1:0] b_taken;
    logic [XLEN-1:0]         b_npc [DECODE_WIDTH];
    logic [XLEN-1:0]         next_pc;
    logic                    ctl_found;
    logic                    ctl_is_branch;
    logic                    ras_push, ras_pop;
    logic [XLEN-1:0]         ras_push_val;

    function automatic logic is_link(input logic [4:0] r);
        return r == 5'd1 || r == 5'd5;
    endfunction

    assign imem_addr_o = pc;

    // PC of the first conditional branch in the bundle (predictor lookup)
    always_comb begin
        logic found;
        found   = 1'b0;
        bp_pc_o = pc;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            if (!found && i < int'(imem_count_i) && imem_rdata_i[i][6:0] inside {7'b1100011, 7'b1101111, 7'b1100111}) begin
                found   = 1'b1;
                bp_pc_o = pc + XLEN'(4 * i);
            end
        end
    end

    always_comb begin
        b_valid       = '0;
        b_taken       = '0;
        next_pc       = pc + XLEN'(4 * 32'(imem_count_i));
        ctl_found     = 1'b0;
        ctl_is_branch = 1'b0;
        ras_push      = 1'b0;
        ras_pop       = 1'b0;
        ras_push_val  = '0;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic [31:0]     ins;
            logic [XLEN-1:0] ipc;
            ins      = imem_rdata_i[i];
            ipc      = pc + XLEN'(4 * i);
            b_npc[i] = ipc + 64'd4;
            if (!ctl_found && i < int'(imem_count_i)) begin
                b_valid[i] = 1'b1;
                case (ins[6:0])
                    7'b1100011: begin  // conditional branch
                        ctl_found     = 1'b1;
                        ctl_is_branch = 1'b1;
                        b_taken[i]    = bp_taken_i;
                        if (bp_taken_i)
                            b_npc[i] = ipc + {{52{ins[31]}}, ins[7], ins[30:25], ins[11:8], 1'b0};
                    end
                    7'b1101111: begin  // JAL
                        ctl_found  = 1'b1;
                        b_taken[i] = 1'b1;
                        b_npc[i]   = ipc + {{44{ins[31]}}, ins[19:12], ins[20], ins[30:21], 1'b0};
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = ipc + 64'd4;
                        end
                    end
                    7'b1100111: begin  // JALR
                        ctl_found = 1'b1;
                        if (is_link(ins[19:15]) && !(is_link(ins[11:7]) && ins[11:7] == ins[19:15])) begin
                            ras_pop    = 1'b1;
                            b_taken[i] = 1'b1;
                            b_npc[i]   = ras[ras_sp];
                        end
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = ipc + 64'd4;
                        end
                    end
                    default: ;
                endcase
                if (ctl_found) next_pc = b_npc[i];
            end
        end
    end

    logic load;
    assign load            = !(|fb_valid_o) || accept_i;
    assign bp_spec_valid_o = load && !flush_i && imem_ready_i && ctl_is_branch;
    assign bp_spec_taken_o = bp_taken_i;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc              <= RESET_PC;
            ras_sp          <= '0;
            fb_valid_o      <= '0;
            fb_pred_taken_o <= '0;
            for (int i = 0; i < RAS_DEPTH; i++) ras[i] <= '0;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= '0;
                fb_inst_o[i]     <= '0;
                fb_pred_npc_o[i] <= '0;
            end
        end else if (flush_i) begin
            pc         <= redirect_pc_i;
            fb_valid_o <= '0;
        end else if (load && !imem_ready_i) begin
            fb_valid_o <= '0;                // instruction cache miss: an empty bundle
        end else if (load) begin
            logic [2:0] sp;
            pc              <= next_pc;
            fb_valid_o      <= b_valid;
            fb_pred_taken_o <= b_taken;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= pc + XLEN'(4 * i);
                fb_inst_o[i]     <= imem_rdata_i[i];
                fb_pred_npc_o[i] <= b_npc[i];
            end
            sp = ras_sp;
            if (ras_pop) sp = sp - 3'd1;
            if (ras_push) begin
                sp      = sp + 3'd1;
                ras[sp] <= ras_push_val;
            end
            ras_sp <= sp;
        end
    end

endmodule : fetch_10wide
