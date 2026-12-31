

module boner_core #(
    parameter int CORE_ID = 0
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        irq_sched,     // interrupt, taken once per rising edge
    // run control: while run is 0 the core holds at pc 0 (and leaves halt);
    // when it is 1 the core executes until it halts (ECALL/EBREAK)
    input  logic        run,
    // host port to the instruction and data memories (one 32-bit word per write)
    input  logic        mem_we,
    input  logic        mem_dmem,      // 0 = imem, 1 = dmem
    input  logic [7:0]  mem_idx,
    input  logic [31:0] mem_wdata,
    input  logic         ext_vreg_we,
    input  logic [4:0]   ext_vreg_idx,
    input  logic [255:0] ext_vreg_wdata,
    output logic [31:0] core_id_out,
    output logic [63:0] cycle_count,
    output logic [63:0] debug_r10,
    output logic        halted
);
    assign core_id_out = 32'(CORE_ID);

    localparam logic [6:0]  OP_IMM      = 7'b0010011;
    localparam logic [6:0]  OP_REG      = 7'b0110011;
    localparam logic [6:0]  OP_BRANCH   = 7'b1100011;
    localparam logic [6:0]  OP_BRIANS   = 7'b0001011;
    localparam logic [6:0]  OP_SYSTEM   = 7'b1110011;
    localparam logic [11:0] CSR_MTVEC   = 12'h305;
    localparam logic [11:0] CSR_MEPC    = 12'h341;
    localparam logic [11:0] CSR_MCAUSE  = 12'h342;
    localparam logic [63:0] CAUSE_TIMER = 64'h8000_0000_0000_0007;

    logic [63:0]  pc          /*verilator public_flat_rw*/;
    logic [63:0]  mepc        /*verilator public_flat_rw*/;
    logic [63:0]  mcause      /*verilator public_flat_rw*/;
    logic [63:0]  mtvec       /*verilator public_flat_rw*/;
    logic [63:0]  regs  [0:31]  /*verilator public_flat_rw*/;
    logic [255:0] vregs [0:31]  /*verilator public_flat_rw*/;
    logic [31:0]  imem  [0:255] /*verilator public_flat_rw*/;
    logic [31:0]  dmem  [0:255] /*verilator public_flat_rw*/;

    wire [31:0] instr      = imem[pc[9:2]];
    wire [6:0]  opcode     = instr[6:0];
    wire [4:0]  rd         = instr[11:7];
    wire [2:0]  funct3     = instr[14:12];
    wire [4:0]  rs1        = instr[19:15];
    wire [4:0]  rs2        = instr[24:20];
    wire [11:0] funct12    = instr[31:20];
    wire        funct7_sub = instr[30];
    wire [63:0] imm_i      = {{52{instr[31]}}, instr[31:20]};
    wire [63:0] imm_b      = {{51{instr[31]}}, instr[31], instr[7], instr[30:25], instr[11:8], 1'b0};
    wire [7:0]  vload_widx = regs[rs1][9:2] + imm_i[9:2];

    wire [20:0] sat3_packed = {
        regs[rs1][29], regs[rs1][25:20],
        regs[rs1][19], regs[rs1][15:10],
        regs[rs1][9],  regs[rs1][5:0]
    };

    function automatic logic eval_3sat(input logic [20:0] c, input logic [63:0] a);
        eval_3sat = (a[c[5:0]] ^ c[6]) | (a[c[12:7]] ^ c[13]) | (a[c[19:14]] ^ c[20]);
    endfunction

    wire [7:0] sat3_v8_mask;
    genvar lane;
    generate
        for (lane = 0; lane < 8; lane = lane + 1) begin : gen_sat3_simd8
            wire [20:0] lp = {
                vregs[rs1][lane*32 + 29], vregs[rs1][lane*32 + 25 : lane*32 + 20],
                vregs[rs1][lane*32 + 19], vregs[rs1][lane*32 + 15 : lane*32 + 10],
                vregs[rs1][lane*32 + 9],  vregs[rs1][lane*32 + 5  : lane*32 + 0]
            };
            assign sat3_v8_mask[lane] = eval_3sat(lp, regs[rs2]);
        end
    endgenerate

    // 256-Variable 8-Wide Parallel 2SAT Implication Propagator (IMP2_STEP_V8)
    wire [4:0]   rs2_hi     = rs2 + 5'd1;
    wire [4:0]   rd_hi      = rd  + 5'd1;
    wire [255:0] cur_trues  = vregs[rs2];
    wire [255:0] cur_falses = vregs[rs2_hi];
    logic [255:0] next_trues, next_falses;
    always_comb begin
        next_trues  = cur_trues;
        next_falses = cur_falses;
        for (int k = 0; k < 8; k++) begin
            logic       src_t, dst_t, active;
            logic [7:0] src_v, dst_v;
            src_v  = vregs[rs1][k*32 +: 8];
            src_t  = vregs[rs1][k*32 + 8];
            dst_v  = vregs[rs1][k*32 + 16 +: 8];
            dst_t  = vregs[rs1][k*32 + 24];
            active = (src_v >= 8'd2) && (dst_v >= 8'd2) &&
                     (src_t ? cur_trues[src_v] : cur_falses[src_v]);
            if (active) begin
                if (dst_t) next_trues[dst_v]  = 1'b1;
                else       next_falses[dst_v] = 1'b1;
            end
        end
    end

    // 256-Variable Single-Cycle Z Carry-Increment & Lower-Bit Clear (Z_CARRY_ADV)
    wire [7:0]   ix_in      = regs[rs2][7:0];
    wire [255:0] z_cleared  = vregs[rs1] & (~256'd0 << ix_in);
    wire [255:0] z_advanced = z_cleared + (256'd1 << ix_in);
    logic [63:0] ix_advanced;
    always_comb begin
        ix_advanced = 64'd256;
        for (int b = 255; b >= 0; b--) begin
            if (z_advanced[b]) ix_advanced = 64'(b);
        end
    end

    // host writes to the memories (no reset: contents are undefined until written)
    always_ff @(posedge clk) begin
        if (mem_we && !mem_dmem) imem[mem_idx] <= mem_wdata;
        if (mem_we &&  mem_dmem) dmem[mem_idx] <= mem_wdata;
    end

    function automatic logic [63:0] bdb_delta_pack(input logic [63:0] curr, input logic [63:0] prev);
        bdb_delta_pack = {
            curr[63:48] - prev[63:48], curr[47:32] - prev[47:32],
            curr[31:16] - prev[31:16], curr[15:0]  - prev[15:0]
        };
    endfunction

    logic [63:0] csr_rdata;
    always_comb begin
        case (funct12)
            CSR_MTVEC:  csr_rdata = mtvec;
            CSR_MEPC:   csr_rdata = mepc;
            CSR_MCAUSE: csr_rdata = mcause;
            default:    csr_rdata = 64'd0;
        endcase
    end

    logic irq_seen;       // the level has been taken (else mepc would be lost the next cycle)
    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc <= 64'd0; mepc <= 64'd0; mcause <= 64'd0;
            mtvec <= 64'h0000_0000_0000_03C0;
            cycle_count <= 64'd0; halted <= 1'b0; irq_seen <= 1'b0;
            for (i = 0; i < 32; i = i + 1) begin regs[i] <= 64'd0; vregs[i] <= 256'd0; end
        end else begin
            if (ext_vreg_we && ext_vreg_idx != 5'd0) vregs[ext_vreg_idx] <= ext_vreg_wdata;
            if (!irq_sched) irq_seen <= 1'b0;
            if (!run) begin
                pc <= 64'd0; halted <= 1'b0; cycle_count <= 64'd0;
            end else if (!halted) begin
            cycle_count <= cycle_count + 64'd1;
            regs[0] <= 64'd0; vregs[0] <= 256'd0;
            if (irq_sched && !irq_seen) begin
                irq_seen <= 1'b1;
                mepc <= pc; mcause <= CAUSE_TIMER; pc <= mtvec;
            end else begin
                case (opcode)
                    OP_IMM: begin
                        if (funct3 == 3'b000 && rd != 5'd0) regs[rd] <= regs[rs1] + imm_i;
                        pc <= pc + 64'd4;
                    end
                    OP_REG: begin
                        if (funct3 == 3'b000 && rd != 5'd0)
                            regs[rd] <= funct7_sub ? (regs[rs1] - regs[rs2]) : (regs[rs1] + regs[rs2]);
                        pc <= pc + 64'd4;
                    end
                    OP_BRANCH: begin
                        if ((funct3 == 3'b000 && regs[rs1] == regs[rs2]) ||
                            (funct3 == 3'b001 && regs[rs1] != regs[rs2]))
                            pc <= pc + imm_b;
                        else
                            pc <= pc + 64'd4;
                    end
                    OP_BRIANS: begin
                        case (funct3)
                            3'b000: if (rd != 5'd0) regs[rd] <= {63'd0, eval_3sat(sat3_packed, regs[rs2])};
                            3'b001: if (rd != 5'd0) regs[rd] <= bdb_delta_pack(regs[rs1], regs[rs2]);
                            3'b010: if (rd != 5'd0) regs[rd] <= {56'd0, sat3_v8_mask};
                            3'b011: if (rd != 5'd0)
                                vregs[rd] <= {
                                    dmem[vload_widx + 8'd7], dmem[vload_widx + 8'd6],
                                    dmem[vload_widx + 8'd5], dmem[vload_widx + 8'd4],
                                    dmem[vload_widx + 8'd3], dmem[vload_widx + 8'd2],
                                    dmem[vload_widx + 8'd1], dmem[vload_widx + 8'd0]
                                };
                            3'b100: begin // 256-var IMP2_STEP_V8
                                if (rd != 5'd0)    vregs[rd]    <= next_trues;
                                if (rd_hi != 5'd0) vregs[rd_hi] <= next_falses;
                                regs[31] <= {63'd0, |(next_trues & next_falses)};
                            end
                            3'b101: begin // 256-var Z_CARRY_ADV
                                if (rd != 5'd0) vregs[rd] <= z_advanced;
                                regs[30] <= ix_advanced;
                            end
                            default: ;
                        endcase
                        pc <= pc + 64'd4;
                    end
                    OP_SYSTEM: begin
                        if (funct3 == 3'b001) begin
                            if (rd != 5'd0) regs[rd] <= csr_rdata;
                            case (funct12)
                                CSR_MTVEC:  mtvec  <= regs[rs1];
                                CSR_MEPC:   mepc   <= regs[rs1];
                                CSR_MCAUSE: mcause <= regs[rs1];
                                default: ;
                            endcase
                            pc <= pc + 64'd4;
                        end else if (funct3 == 3'b000 && funct12 == 12'h302) begin
                            mcause <= 64'd0; pc <= mepc;
                        end else halted <= 1'b1;
                    end
                    default: pc <= pc + 64'd4;
                endcase
            end
            end
        end
    end
    assign debug_r10 = regs[10];
endmodule
