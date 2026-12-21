// BriansRISCV M-Class core: superscalar out-of-order RV64IM + Zicsr + Zifencei.
//
//   fetch (TAGE + RAS) -> fetch buffer -> decode + rename + dispatch
//     -> issue queue -> NUM_ALU ALU pipes / multiply-divide unit
//     -> reorder buffer -> in-order retirement (loads, stores, CSRs, traps)
module riscv_mclass_top
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic [XLEN-1:0]         hart_id_i,

    // Instruction port: DECODE_WIDTH words starting at imem_addr_o
    output logic [XLEN-1:0]         imem_addr_o,
    input  logic [31:0]             imem_rdata_i   [DECODE_WIDTH],
    input  logic                    imem_ready_i,
    input  logic [$clog2(DECODE_WIDTH+1)-1:0] imem_count_i,

    // Data port (to the L1 data cache)
    output logic                    dreq_o,
    output logic                    dwe_o,
    output logic [XLEN-1:0]         daddr_o,
    output logic [1:0]              dsize_o,
    output logic [XLEN-1:0]         dwdata_o,
    input  logic                    dready_i,
    input  logic [XLEN-1:0]         drdata_i,

    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,

    // Telemetry
    output logic                    core_stall_o,    // fetch buffer full but not accepted
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic                    branch_flush_o,
    output logic [XLEN-1:0]         recover_pc_o,
    output logic [63:0]             minstret_o
);

    localparam int unsigned NRD = 2 * NUM_ALU + 2;
    localparam int unsigned NWR = NUM_ALU + 2;

    logic flush;
    logic [XLEN-1:0] redirect_pc;

    // fetch
    logic [DECODE_WIDTH-1:0] fb_valid, fb_pred_taken;
    logic [XLEN-1:0]         fb_pc [DECODE_WIDTH];
    logic [31:0]             fb_inst [DECODE_WIDTH];
    logic [XLEN-1:0]         fb_pred_npc [DECODE_WIDTH];
    logic [XLEN-1:0]         bp_pc;
    logic                    bp_taken, bp_spec_valid, bp_spec_taken;

    // decode / rename
    decoded_uop_t             dec_uops [DECODE_WIDTH];
    logic                     accept;
    logic [DECODE_WIDTH-1:0]  disp_valid, disp_iq;
    decoded_uop_t             disp_uop [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] disp_prs1 [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] disp_prs2 [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] disp_prd [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] disp_old_prd [DECODE_WIDTH];
    logic [ROB_IDX_BITS-1:0]  disp_rob [DECODE_WIDTH];
    logic [ROB_IDX_BITS:0]    rob_space;
    logic [$clog2(IQ_ENTRIES+1)-1:0] iq_space;

    // issue
    logic [NUM_ALU-1:0]       alu_valid;
    decoded_uop_t             alu_uop [NUM_ALU];
    logic [PHYS_REG_BITS-1:0] alu_prs1 [NUM_ALU];
    logic [PHYS_REG_BITS-1:0] alu_prs2 [NUM_ALU];
    logic [PHYS_REG_BITS-1:0] alu_prd [NUM_ALU];
    logic [ROB_IDX_BITS-1:0]  alu_rob [NUM_ALU];
    logic [XLEN-1:0]          alu_a [NUM_ALU];
    logic [XLEN-1:0]          alu_b [NUM_ALU];
    alu_wb_t                  alu_wb [NUM_ALU];
    logic                     mdu_valid, mdu_ready;
    decoded_uop_t             mdu_uop;
    logic [PHYS_REG_BITS-1:0] mdu_prs1, mdu_prs2, mdu_prd;
    logic [ROB_IDX_BITS-1:0]  mdu_rob;
    logic [XLEN-1:0]          mdu_a, mdu_b;
    logic                     mdu_wb_valid;
    logic [PHYS_REG_BITS-1:0] mdu_wb_prd;
    logic [ROB_IDX_BITS-1:0]  mdu_wb_rob;
    logic [XLEN-1:0]          mdu_wb_data;

    // register file ports
    logic [PHYS_REG_BITS-1:0] rf_raddr [NRD];
    logic [XLEN-1:0]          rf_rdata [NRD];
    logic [NWR-1:0]           rf_we;
    logic [PHYS_REG_BITS-1:0] rf_waddr [NWR];
    logic [XLEN-1:0]          rf_wdata [NWR];

    // retirement
    logic [DECODE_WIDTH-1:0]  cm_valid, cm_has_rd, cm_br_valid, cm_br_taken;
    logic [4:0]               cm_rd [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] cm_prd [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] cm_old_prd [DECODE_WIDTH];
    logic [XLEN-1:0]          cm_br_pc [DECODE_WIDTH];
    logic                     cm_wb_valid;
    logic [PHYS_REG_BITS-1:0] cm_wb_prd;
    logic [XLEN-1:0]          cm_wb_data;

    assign core_stall_o   = (|fb_valid) && !accept;
    assign commit_valid_o = cm_valid;
    assign branch_flush_o = flush;
    assign recover_pc_o   = redirect_pc;

    fetch_10wide u_fetch (
        .clk            (clk),
        .rst_n          (rst_n),
        .flush_i        (flush),
        .redirect_pc_i  (redirect_pc),
        .accept_i       (accept),
        .imem_addr_o    (imem_addr_o),
        .imem_rdata_i   (imem_rdata_i),
        .imem_ready_i   (imem_ready_i),
        .imem_count_i   (imem_count_i),
        .bp_pc_o        (bp_pc),
        .bp_taken_i     (bp_taken),
        .bp_spec_valid_o(bp_spec_valid),
        .bp_spec_taken_o(bp_spec_taken),
        .fb_valid_o     (fb_valid),
        .fb_pc_o        (fb_pc),
        .fb_inst_o      (fb_inst),
        .fb_pred_taken_o(fb_pred_taken),
        .fb_pred_npc_o  (fb_pred_npc)
    );

    tage_predictor u_tage (
        .clk        (clk),
        .rst_n      (rst_n),
        .pred_pc    (bp_pc),
        .pred_taken (bp_taken),
        .spec_valid (bp_spec_valid),
        .spec_taken (bp_spec_taken),
        .cm_valid   (cm_br_valid),
        .cm_pc      (cm_br_pc),
        .cm_taken   (cm_br_taken),
        .flush_i    (flush)
    );

    decode_10wide u_decode (
        .fetch_valid_i  (fb_valid),
        .fetch_pc_i     (fb_pc),
        .fetch_inst_i   (fb_inst),
        .fetch_pred_tk_i(fb_pred_taken),
        .fetch_pred_tg_i(fb_pred_npc),
        .uops_o         (dec_uops)
    );

    rename_10wide u_rename (
        .clk             (clk),
        .rst_n           (rst_n),
        .flush_i         (flush),
        .uops_i          (dec_uops),
        .rob_space_i     (rob_space),
        .iq_space_i      (iq_space),
        .commit_valid_i  (cm_valid),
        .commit_has_rd_i (cm_has_rd),
        .commit_rd_i     (cm_rd),
        .commit_prd_i    (cm_prd),
        .commit_old_prd_i(cm_old_prd),
        .accept_o        (accept),
        .disp_valid_o    (disp_valid),
        .disp_iq_o       (disp_iq),
        .disp_uop_o      (disp_uop),
        .disp_prs1_o     (disp_prs1),
        .disp_prs2_o     (disp_prs2),
        .disp_prd_o      (disp_prd),
        .disp_old_prd_o  (disp_old_prd)
    );

    issue_queue u_iq (
        .clk           (clk),
        .rst_n         (rst_n),
        .flush_i       (flush),
        .disp_valid_i  (disp_valid),
        .disp_iq_i     (disp_iq),
        .disp_uop_i    (disp_uop),
        .disp_prs1_i   (disp_prs1),
        .disp_prs2_i   (disp_prs2),
        .disp_prd_i    (disp_prd),
        .disp_rob_i    (disp_rob),
        .iq_space_o    (iq_space),
        .mdu_wb_valid_i(mdu_wb_valid),
        .mdu_wb_prd_i  (mdu_wb_prd),
        .cm_wb_valid_i (cm_wb_valid),
        .cm_wb_prd_i   (cm_wb_prd),
        .alu_valid_o   (alu_valid),
        .alu_uop_o     (alu_uop),
        .alu_prs1_o    (alu_prs1),
        .alu_prs2_o    (alu_prs2),
        .alu_prd_o     (alu_prd),
        .alu_rob_o     (alu_rob),
        .mdu_ready_i   (mdu_ready),
        .mdu_valid_o   (mdu_valid),
        .mdu_uop_o     (mdu_uop),
        .mdu_prs1_o    (mdu_prs1),
        .mdu_prs2_o    (mdu_prs2),
        .mdu_prd_o     (mdu_prd),
        .mdu_rob_o     (mdu_rob)
    );

    always_comb begin
        for (int a = 0; a < NUM_ALU; a++) begin
            rf_raddr[2*a]     = alu_prs1[a];
            rf_raddr[2*a + 1] = alu_prs2[a];
            alu_a[a]          = rf_rdata[2*a];
            alu_b[a]          = rf_rdata[2*a + 1];
            rf_we[a]          = alu_wb[a].valid && alu_wb[a].wr_reg;
            rf_waddr[a]       = alu_wb[a].prd;
            rf_wdata[a]       = alu_wb[a].result;
        end
        rf_raddr[2*NUM_ALU]     = mdu_prs1;
        rf_raddr[2*NUM_ALU + 1] = mdu_prs2;
        mdu_a                   = rf_rdata[2*NUM_ALU];
        mdu_b                   = rf_rdata[2*NUM_ALU + 1];
        rf_we[NUM_ALU]          = mdu_wb_valid;
        rf_waddr[NUM_ALU]       = mdu_wb_prd;
        rf_wdata[NUM_ALU]       = mdu_wb_data;
        rf_we[NUM_ALU + 1]      = cm_wb_valid;
        rf_waddr[NUM_ALU + 1]   = cm_wb_prd;
        rf_wdata[NUM_ALU + 1]   = cm_wb_data;
    end

    phys_regfile #(.NREAD(NRD), .NWRITE(NWR)) u_prf (
        .clk    (clk),
        .rst_n  (rst_n),
        .raddr_i(rf_raddr),
        .rdata_o(rf_rdata),
        .we_i   (rf_we),
        .waddr_i(rf_waddr),
        .wdata_i(rf_wdata)
    );

    exec_21pipe_engine u_exec (
        .clk           (clk),
        .rst_n         (rst_n),
        .flush_i       (flush),
        .alu_valid_i   (alu_valid),
        .alu_uop_i     (alu_uop),
        .alu_prd_i     (alu_prd),
        .alu_rob_i     (alu_rob),
        .alu_a_i       (alu_a),
        .alu_b_i       (alu_b),
        .alu_wb_o      (alu_wb),
        .mdu_valid_i   (mdu_valid),
        .mdu_uop_i     (mdu_uop),
        .mdu_prd_i     (mdu_prd),
        .mdu_rob_i     (mdu_rob),
        .mdu_a_i       (mdu_a),
        .mdu_b_i       (mdu_b),
        .mdu_ready_o   (mdu_ready),
        .mdu_wb_valid_o(mdu_wb_valid),
        .mdu_wb_prd_o  (mdu_wb_prd),
        .mdu_wb_rob_o  (mdu_wb_rob),
        .mdu_wb_data_o (mdu_wb_data)
    );

    rob_640 u_rob (
        .clk           (clk),
        .rst_n         (rst_n),
        .hart_id_i     (hart_id_i),
        .disp_valid_i  (disp_valid),
        .disp_uop_i    (disp_uop),
        .disp_prd_i    (disp_prd),
        .disp_old_prd_i(disp_old_prd),
        .disp_rob_idx_o(disp_rob),
        .rob_space_o   (rob_space),
        .alu_wb_i      (alu_wb),
        .mdu_wb_valid_i(mdu_wb_valid),
        .mdu_wb_rob_i  (mdu_wb_rob),
        .mdu_wb_data_i (mdu_wb_data),
        .cm_valid_o    (cm_valid),
        .cm_has_rd_o   (cm_has_rd),
        .cm_rd_o       (cm_rd),
        .cm_prd_o      (cm_prd),
        .cm_old_prd_o  (cm_old_prd),
        .cm_br_valid_o (cm_br_valid),
        .cm_br_pc_o    (cm_br_pc),
        .cm_br_taken_o (cm_br_taken),
        .cm_wb_valid_o (cm_wb_valid),
        .cm_wb_prd_o   (cm_wb_prd),
        .cm_wb_data_o  (cm_wb_data),
        .flush_o       (flush),
        .redirect_pc_o (redirect_pc),
        .dreq_o        (dreq_o),
        .dwe_o         (dwe_o),
        .daddr_o       (daddr_o),
        .dsize_o       (dsize_o),
        .dwdata_o      (dwdata_o),
        .dready_i      (dready_i),
        .drdata_i      (drdata_i),
        .irq_msip_i    (irq_msip_i),
        .irq_mtip_i    (irq_mtip_i),
        .irq_meip_i    (irq_meip_i),
        .minstret_o    (minstret_o)
    );

endmodule : riscv_mclass_top
