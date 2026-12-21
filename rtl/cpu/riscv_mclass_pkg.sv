// BriansRISCV M-Class core: shared parameters and types.
//
// The core is a superscalar out-of-order RV64IM + Zicsr + Zifencei machine-mode
// core: register renaming onto a physical register file, a reorder buffer with
// precise traps, an issue queue with busy-table wakeup, NUM_ALU single-cycle
// integer/branch/address pipes and one multiply/divide unit. Loads, stores and
// CSR accesses are performed in order at retirement.
//
// Every size below can be overridden at build time for testing, e.g.
//   +define+BRV_WIDTH=2 +define+BRV_ROB=16  (Verilator command line)
package riscv_mclass_pkg;

    localparam int unsigned XLEN = 64;

`ifdef BRV_WIDTH
    localparam int unsigned DECODE_WIDTH = `BRV_WIDTH;
`else
    localparam int unsigned DECODE_WIDTH = 10;   // fetch / decode / rename / retire width
`endif
`ifdef BRV_ROB
    localparam int unsigned ROB_ENTRIES = `BRV_ROB;
`else
    localparam int unsigned ROB_ENTRIES = 640;   // reorder buffer entries
`endif
`ifdef BRV_PREGS
    localparam int unsigned PHYS_INT_REGS = `BRV_PREGS;
`else
    localparam int unsigned PHYS_INT_REGS = 384; // physical integer registers
`endif
`ifdef BRV_IQ
    localparam int unsigned IQ_ENTRIES = `BRV_IQ;
`else
    localparam int unsigned IQ_ENTRIES = 64;     // unified issue queue entries
`endif
`ifdef BRV_ALU
    localparam int unsigned NUM_ALU = `BRV_ALU;
`else
    localparam int unsigned NUM_ALU = 6;         // single-cycle ALU / branch / AGU pipes
`endif

    localparam int unsigned PHYS_REG_BITS = $clog2(PHYS_INT_REGS);
    localparam int unsigned ROB_IDX_BITS  = $clog2(ROB_ENTRIES);
    localparam int unsigned GHIST_LEN     = 160;  // global branch history (TAGE)
`ifdef BRV_RESET_PC
    localparam logic [XLEN-1:0] RESET_PC  = `BRV_RESET_PC;   // BriansChip: the boot ROM
`else
    localparam logic [XLEN-1:0] RESET_PC  = 64'h0000_0000_8000_0000;
`endif

    // Uop classes. Classes from C_LOAD upward retire alone at the ROB head.
    typedef enum logic [3:0] {
        C_ALU     = 4'd0,
        C_BRANCH  = 4'd1,
        C_JAL     = 4'd2,
        C_JALR    = 4'd3,
        C_MUL     = 4'd4,
        C_DIV     = 4'd5,
        C_LOAD    = 4'd6,
        C_STORE   = 4'd7,
        C_CSR     = 4'd8,
        C_ECALL   = 4'd9,
        C_EBREAK  = 4'd10,
        C_MRET    = 4'd11,
        C_FENCE   = 4'd12,
        C_FENCEI  = 4'd13,
        C_WFI     = 4'd14,
        C_ILLEGAL = 4'd15
    } uop_class_e;

    typedef enum logic [3:0] {
        A_ADD  = 4'd0,
        A_SUB  = 4'd1,
        A_SLL  = 4'd2,
        A_SLT  = 4'd3,
        A_SLTU = 4'd4,
        A_XOR  = 4'd5,
        A_SRL  = 4'd6,
        A_SRA  = 4'd7,
        A_OR   = 4'd8,
        A_AND  = 4'd9,
        A_SWAP = 4'd10  // custom-0 IGDC bit-block swap
    } alu_op_e;

    typedef struct packed {
        logic               valid;
        logic [XLEN-1:0]    pc;
        logic [31:0]        inst;
        logic               fused;      // LUI rd + ADDI rd,rd fused into one uop
        logic [31:0]        inst2;      // the absorbed ADDI (trace only)
        uop_class_e         cls;
        alu_op_e            aluop;
        logic [2:0]         funct3;
        logic               is_w;       // 32-bit (W) operation
        logic [4:0]         rd;
        logic [4:0]         rs1;
        logic [4:0]         rs2;
        logic               uses_rd;    // writes a register other than x0
        logic               uses_rs1;
        logic               uses_rs2;
        logic               use_imm;    // second ALU operand is imm
        logic               src1_pc;    // first ALU operand is pc (AUIPC)
        logic [XLEN-1:0]    imm;
        logic               pred_taken;
        logic [XLEN-1:0]    pred_npc;   // predicted next pc (control uops)
    } decoded_uop_t;

    // Result of one ALU pipe, written back in the cycle it issues.
    typedef struct packed {
        logic                     valid;
        logic [ROB_IDX_BITS-1:0]  rob_idx;
        logic                     wr_reg;     // write prd in the register file
        logic [PHYS_REG_BITS-1:0] prd;
        logic [XLEN-1:0]          result;     // rd value, or address for loads/stores
        logic [XLEN-1:0]          data;       // store data / CSR source operand
        logic                     mispred;
        logic [XLEN-1:0]          npc;        // actual next pc for control uops
        logic                     taken;
        logic                     exc;        // instruction-address-misaligned
        logic [XLEN-1:0]          tval;
    } alu_wb_t;

    function automatic logic is_head_only(uop_class_e c);
        return c >= C_LOAD;
    endfunction

endpackage : riscv_mclass_pkg
