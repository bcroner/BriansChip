// BriansOmnibus hart: single-issue, in-order, five stages (IF ID EX MEM WB).
//   RV64IMAFDC + Zicsr + Zifencei with M, S and U modes, Sv39, PMP and two debug triggers;
//   RVV subset, X-Omnibus flag ops and CSRs. User mode may use X-Omnibus once CSR 0x5C0 allows it.
//   * Floating point issues from MEM into a pipelined unit, one operation per cycle, and leaves
//     the integer pipeline at once: nothing after MEM can fault. A busy bit per FP register makes
//     a later reader or writer of the same register wait. Results for integer registers are waited
//     for in MEM. Vector floating point streams its elements through the same unit.
//   * Every architectural side effect happens in MEM, so traps are precise.
//   * Misaligned scalar loads and stores to RAM work in hardware (x86 guests need them).
//   * Stores go through a four-entry store buffer. With CSR 0x7C0 = 0 (RVWMO) a store may
//     merge into any waiting entry, which can make it visible before an older store; with
//     CSR 0x7C0 = 1 it is a strict FIFO, which is x86-TSO.
//   * A store to a page marked "translated code" traps before it is performed:
//     mcause 24 (designated for custom use), mtval = guest address. The page watch looks at the
//     address after Sv39, so it also works underneath an operating system.
//   * The L1 caches are indexed by the page offset and tagged with physical addresses. Fetch and
//     data each have a micro-TLB that holds pages which have passed every check.
module omnibus_rv64_cpu #(
    parameter logic [63:0] HART_ID  = 64'd0,
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0000_0000_8000_0000,
    parameter int PAW = 32                 // physical address bits; 48 lets bit 47 reach another die
)(
    input  logic         clk,
    input  logic         rst_n,

    // bus master: one request held until ack
    output logic         bus_req,
    output logic [2:0]   bus_kind,      // 0 line read, 1 write, 2 AMO, 3 LR, 4 SC, 5 I/O read, 6 I/O write
    output logic [63:0]  bus_addr,
    output logic [1:0]   bus_size,
    output logic [4:0]   bus_amo,
    output logic [255:0] bus_wdata,
    output logic [31:0]  bus_wstrb,
    input  logic         bus_ack,
    input  logic [255:0] bus_rdata,

    // another hart wrote this 32-byte line
    input  logic         snoop_valid,
    input  logic [63:0]  snoop_addr,

    // page-watch TLB programming
    input  logic         tlb_we,
    input  logic [3:0]   tlb_slot,
    input  logic [51:0]  cfg_gva_vpn,
    input  logic [51:0]  cfg_hpa_ppn,
    input  logic         cfg_is_jit_code,
    input  logic         cfg_valid,

    input  logic         irq_software,
    input  logic         irq_timer,
    input  logic         irq_external,
    input  logic         irq_s_external,
    input  logic [63:0]  mtime,

    // guest SIMD register window
    input  logic [1:0]   guest_isa,
    input  logic [4:0]   guest_vreg_idx,
    input  logic         guest_vreg_we,
    input  logic [255:0] guest_vreg_wdata,
    output logic [255:0] guest_vreg_rdata,

    output logic         smc_trap_valid,
    output logic [63:0]  smc_trap_gpa,
    output logic         tso_memory_en,
    output logic [4:0]   shadow_flags_out,

    // retirement trace
    output logic         commit_valid,
    output logic [63:0]  commit_pc,
    output logic [31:0]  commit_inst,
    output logic         commit_we,
    output logic [4:0]   commit_rd,
    output logic [63:0]  commit_data
);
    localparam logic [4:0] C_BRANCH = 5'd1, C_JAL = 5'd2, C_JALR = 5'd3,
        C_LOAD = 5'd4, C_STORE = 5'd5, C_AMO = 5'd6, C_MULDIV = 5'd7, C_SYS = 5'd8,
        C_FENCE = 5'd9, C_FENCEI = 5'd10, C_VSET = 5'd11, C_VLOAD = 5'd12,
        C_VSTORE = 5'd13, C_VALU = 5'd14, C_XOMNI = 5'd15, C_FP = 5'd16, C_VFP = 5'd17;
    localparam logic [2:0] K_LINE = 3'd0, K_WRITE = 3'd1, K_AMO = 3'd2, K_LR = 3'd3,
        K_SC = 3'd4, K_IOR = 3'd5, K_IOW = 3'd6;
    localparam logic [31:0] NOP = 32'h0000_0013;

    function automatic logic is_ram(input logic [63:0] a);
        is_ram = (a >= 64'h8000_0000) && (a < 64'h8000_0000 + RAM_BYTES);
    endfunction

    // ------------------------------------------------------------------ L1 caches
    // 4 KB each, direct mapped, 32-byte lines, D side write-through without write-allocate.
    logic         ic_hit, dc_hit, l1_inval, own_write;
    logic [255:0] if_line, dc_line;
    logic [PAW-1:5] l1_maddr;
    logic [255:0] l1_wdata;
    logic         ic_fill, dc_fill;

    // ------------------------------------------------------------------ pipeline registers
    logic [63:0] pc;
    logic        d_valid, d_fault, d_access, d_rvc;
    logic [63:0] d_pc, d_ftval;
    logic [31:0] d_inst, d_raw;                // d_raw: as it was in memory, for mtval

    logic        x_rvc;
    logic [31:0] x_raw;
    logic [63:0] x_tval;
    logic        x_valid, x_exc, x_wr, x_late, x_flagwe;
    logic [63:0] x_pc, x_a, x_b, x_imm, x_cause;
    logic [31:0] x_inst;
    logic [4:0]  x_cls;
    logic [4:0]  x_rs1, x_rs2, x_rd;

    logic        m_rvc;
    logic [31:0] m_raw;
    logic        m_valid, m_exc, m_wr, m_late, m_flagwe;
    logic [63:0] m_pc, m_a, m_b, m_res, m_cause, m_tval;
    logic [31:0] m_inst;
    logic [4:0]  m_cls;
    logic [4:0]  m_rd, m_flags;

    logic        w_valid, w_wr;
    logic [4:0]  w_rd;
    logic [63:0] w_data, w_pc;
    logic [31:0] w_inst;

    logic d_ready, x_ready, m_ready, m_done;
    logic redirect, flush_all;
    logic [63:0] redirect_pc, flush_pc;

    // ------------------------------------------------------------------ privilege and translation
    localparam logic [1:0] PRV_U = 2'b00, PRV_S = 2'b01, PRV_M = 2'b11;
    logic [1:0]  priv, dpriv, ms_mpp;
    logic        ms_mprv, ms_sum, ms_mxr, satp_on, vm_flush;
    logic [43:0] satp_ppn;
    logic        w_req, w_ack, pmp_i, pmp_d, pmp_w, pmp_hit, ut_clear;
    logic [63:0] w_addr, w_pte, pmp_rd;
    assign dpriv = ms_mprv ? ms_mpp : priv;

    // fetch: iu_*, data: du_*; ix_/iw_/ip_ and dx_/dw_/dp_ are the slow path behind each
    logic        iu_hit, iu_io, iu_fault, ix_req, ix_write, ix_ok, ix_fault, ix_access;
    logic        du_need, du_hit, du_io, du_fault, dx_req, dx_write, dx_ok, dx_fault, dx_access, dw_hit, dw_trap;
    logic [1:0]  iu_kind, du_kind;
    logic [PAW-13:0] iu_page, iu_fpage, ip_page, du_page, du_fpage, dp_page;
    logic [51:0] ix_page, iw_page, dx_page, dw_page;
    logic [63:0] ix_pa, dx_pa, dw_pa, fpc, va_now;
    logic        m_iswr, du_ram_only, du_misaligned;
    omnibus_utlb #(.PW(PAW - 12), .RAM_PAGES(RAM_BYTES[63:12]), .LINKS(PAW >= 48)) u_iutlb (
        .clk(clk), .rst_n(rst_n), .clear(ut_clear), .kill(flush_all || redirect), .need(1'b1), .page(fpc[63:12]),
        .mode({priv, 3'b000}), .write(1'b0), .ram_only(1'b1), .misaligned(1'b0), .hit(iu_hit), .io(iu_io), .pa_page(iu_page),
        .fault(iu_fault), .kind(iu_kind), .fault_page(iu_fpage),
        .x_req(ix_req), .x_page(ix_page), .x_write(ix_write), .x_ok(ix_ok), .x_fault(ix_fault), .x_access(ix_access), .x_pa_page(ix_pa[63:12]),
        .w_page(iw_page), .w_hit(1'b0), .w_trap(1'b0), .w_pa_page(iw_page), .p_page(ip_page), .p_ok(pmp_i)
    );
    omnibus_utlb #(.PW(PAW - 12), .RAM_PAGES(RAM_BYTES[63:12]), .LINKS(PAW >= 48)) u_dutlb (
        .clk(clk), .rst_n(rst_n), .clear(ut_clear), .kill(trap || m_ready), .need(du_need), .page(va_now[63:12]),
        .mode({dpriv, ms_sum, ms_mxr, 1'b0}), .write(m_iswr), .ram_only(du_ram_only), .misaligned(du_misaligned),
        .hit(du_hit), .io(du_io), .pa_page(du_page), .fault(du_fault), .kind(du_kind), .fault_page(du_fpage),
        .x_req(dx_req), .x_page(dx_page), .x_write(dx_write), .x_ok(dx_ok), .x_fault(dx_fault), .x_access(dx_access), .x_pa_page(dx_pa[63:12]),
        .w_page(dw_page), .w_hit(dw_hit), .w_trap(dw_trap), .w_pa_page(dw_pa[63:12]), .p_page(dp_page), .p_ok(pmp_d)
    );
    omnibus_sv39 #(.RAM_BYTES(RAM_BYTES)) u_sv39 (
        .clk(clk), .rst_n(rst_n), .flush(vm_flush), .root_ppn(satp_ppn),
        .i_en(ix_req && satp_on && priv != PRV_M), .i_va({ix_page, 12'd0}), .i_user(priv == PRV_U), .i_clear(flush_all || redirect),
        .i_ok(ix_ok), .i_fault(ix_fault), .i_access(ix_access), .i_pa(ix_pa),
        .d_en(dx_req && satp_on && dpriv != PRV_M), .d_va({dx_page, 12'd0}), .d_write(dx_write), .d_user(dpriv == PRV_U),
        .d_sum(ms_sum), .d_mxr(ms_mxr), .d_clear(trap || m_ready),
        .d_ok(dx_ok), .d_fault(dx_fault), .d_access(dx_access), .d_pa(dx_pa),
        .w_req(w_req), .w_addr(w_addr), .w_allow(pmp_w), .w_ack(w_ack), .w_pte(w_pte)
    );
    logic [63:0] smc_gpa_unused;
    omnibus_mmu u_mmu (
        .clk(clk), .rst_n(rst_n), .tlb_we(tlb_we), .tlb_slot(tlb_slot),
        .cfg_gva_vpn(cfg_gva_vpn), .cfg_hpa_ppn(cfg_hpa_ppn), .cfg_is_jit_code(cfg_is_jit_code), .cfg_valid(cfg_valid),
        .mem_req_valid(1'b1), .mem_is_write(dx_write), .guest_vaddr({dw_page, 12'd0}), .tlb_hit(dw_hit), .host_paddr(dw_pa),
        .smc_trap_valid(dw_trap), .smc_trap_gpa(smc_gpa_unused)
    );
    omnibus_pmp #(.PW(PAW - 12)) u_pmp (
        .clk(clk), .rst_n(rst_n), .csr_we(csr_we), .csr_addr(csr_a), .csr_wdata(csr_wd), .csr_rdata(pmp_rd), .csr_hit(pmp_hit),
        .i_page(ip_page), .i_priv(priv), .i_ok(pmp_i),
        .d_page(dp_page), .d_priv(dpriv), .d_write(dx_write), .d_ok(pmp_d), .w_page(w_addr[PAW-1:12]), .w_ok(pmp_w)
    );
    assign ut_clear = vm_flush || tlb_we || (csr_we && pmp_hit);

    // ------------------------------------------------------------------ IF
    // Instructions are 16 or 32 bits on a 16-bit boundary. A 32-bit one that crosses a cache line,
    // and so perhaps a page, is fetched in two halves: pc is where it starts, fpc what is fetched.
    logic         if_hit, if_go, if_fault, if_split, if_c, half_v;
    logic [15:0]  half_lo, if_par;
    logic [31:0]  if_inst, if_raw, if_exp;
    logic [63:0]  fpc_next;
    assign fpc_next = fpc + ((half_v || if_c || if_split) ? 64'd2 : 64'd4);
    assign if_hit   = iu_hit && ic_hit;
    assign if_fault = iu_fault;
    assign if_par   = if_line[{fpc[4:1], 4'd0} +: 16];
    assign if_c     = !half_v && (if_par[1:0] != 2'b11);
    assign if_split = !half_v && !if_c && (fpc[4:1] == 4'hF);
    assign if_go    = if_hit && !if_split;
    omnibus_rvc u_rvc (.c16(if_par), .inst(if_exp));
    always_comb begin
        if (half_v)    if_raw = {if_par, half_lo};
        else if (if_c) if_raw = {16'd0, if_par};
        else           if_raw = {if_line[{fpc[4:1] + 4'd1, 4'd0} +: 16], if_par};
        if_inst = if_c ? if_exp : if_raw;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc <= RESET_PC; fpc <= RESET_PC; d_valid <= 1'b0; d_fault <= 1'b0; d_access <= 1'b0; d_pc <= 64'd0; d_inst <= NOP;
            d_raw <= NOP; d_rvc <= 1'b0; d_ftval <= 64'd0; half_v <= 1'b0; half_lo <= 16'd0;
        end else if (flush_all) begin
            pc <= flush_pc; fpc <= flush_pc; d_valid <= 1'b0; half_v <= 1'b0;
        end else if (redirect) begin
            pc <= redirect_pc; fpc <= redirect_pc; d_valid <= 1'b0; half_v <= 1'b0;
        end else if (d_ready) begin
            d_valid  <= if_go || if_fault;
            d_fault  <= if_fault;
            d_access <= (iu_kind != 2'd0);
            d_ftval  <= fpc;
            d_pc     <= pc;
            d_inst   <= if_fault ? NOP : if_inst;
            d_raw    <= if_raw;
            d_rvc    <= if_c;
            if (if_hit && !if_fault) begin
                half_v <= if_split;
                fpc    <= fpc_next;
                if (if_split) half_lo <= if_par;
                else          pc <= fpc_next;
            end
        end
    end

    // ------------------------------------------------------------------ ID
    logic [4:0]  dec_rs1, dec_rs2, dec_rd;
    logic [11:0] dec_csr_unused;
    logic [4:0]  dec_cls;
    logic [63:0] dec_imm;
    logic        dec_u1, dec_u2, dec_wr, dec_late, dec_flag, dec_cust_unused, dec_ill;
    omnibus_decoder u_dec (
        .inst(d_inst), .rs1(dec_rs1), .rs2(dec_rs2), .rd(dec_rd), .csr_addr(dec_csr_unused),
        .cls(dec_cls), .imm(dec_imm), .use_rs1(dec_u1), .use_rs2(dec_u2), .writes_rd(dec_wr),
        .late_result(dec_late), .flag_update_en(dec_flag), .is_omnibus_custom(dec_cust_unused),
        .illegal(dec_ill)
    );

    logic [63:0] gpr1, gpr2, gpr3_unused;
    omnibus_regfile u_gpr (
        .clk(clk), .rst_n(rst_n), .ra(dec_rs1), .rb(dec_rs2), .rc(5'd0), .qa(gpr1), .qb(gpr2), .qc(gpr3_unused),
        .we0(1'b0), .wa0(5'd0), .wd0(64'd0), .we1(w_valid && w_wr && w_rd != 5'd0), .wa1(w_rd), .wd1(w_data)
    );
    logic [63:0] rf1, rf2;
    always_comb begin
        rf1 = (dec_rs1 == 5'd0) ? 64'd0 : gpr1;
        rf2 = (dec_rs2 == 5'd0) ? 64'd0 : gpr2;
        if (w_valid && w_wr && w_rd != 5'd0 && w_rd == dec_rs1) rf1 = w_data;
        if (w_valid && w_wr && w_rd != 5'd0 && w_rd == dec_rs2) rf2 = w_data;
    end

    // A result produced in MEM cannot reach EX in time: hold the consumer in ID.
    logic hazard;
    assign hazard = x_valid && x_wr && x_late && (x_rd != 5'd0) &&
                    ((dec_u1 && dec_rs1 == x_rd) || (dec_u2 && dec_rs2 == x_rd));
    assign d_ready = !d_valid || (x_ready && !hazard);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            x_valid <= 1'b0; x_exc <= 1'b0; x_wr <= 1'b0; x_late <= 1'b0; x_flagwe <= 1'b0;
            x_pc <= 64'd0; x_a <= 64'd0; x_b <= 64'd0; x_imm <= 64'd0; x_cause <= 64'd0;
            x_raw <= 32'd0; x_rvc <= 1'b0; x_tval <= 64'd0;
            x_inst <= NOP; x_cls <= 5'd0; x_rs1 <= 5'd0; x_rs2 <= 5'd0; x_rd <= 5'd0;
        end else if (flush_all || redirect) begin
            x_valid <= 1'b0;
        end else if (x_ready) begin
            x_valid  <= d_valid && !hazard;
            x_pc     <= d_pc;
            x_inst   <= d_inst;
            x_raw    <= d_raw;
            x_rvc    <= d_rvc;
            x_tval   <= d_fault ? d_ftval : {32'd0, d_raw};
            x_cls    <= dec_cls;
            x_imm    <= dec_imm;
            x_rs1    <= dec_u1 ? dec_rs1 : 5'd0;
            x_rs2    <= dec_u2 ? dec_rs2 : 5'd0;
            x_rd     <= dec_rd;
            x_a      <= rf1;
            x_b      <= rf2;
            x_wr     <= dec_wr && !d_fault;
            x_late   <= dec_late;
            x_flagwe <= dec_flag && !d_fault;
            x_exc    <= d_fault || dec_ill;
            x_cause  <= !d_fault ? 64'd2 : d_access ? 64'd1 : 64'd12;
        end else begin
            // EX is stalled while its producers leave WB: capture forwarded operands now.
            x_a <= fwd_a;
            x_b <= fwd_b;
        end
    end

    // ------------------------------------------------------------------ EX
    logic [63:0] fwd_a, fwd_b, m_fwd;
    logic        fwd_wait;
    assign m_fwd = m_res;
    always_comb begin
        fwd_a = x_a; fwd_b = x_b; fwd_wait = 1'b0;
        if (w_valid && w_wr && w_rd != 5'd0 && w_rd == x_rs1) fwd_a = w_data;
        if (w_valid && w_wr && w_rd != 5'd0 && w_rd == x_rs2) fwd_b = w_data;
        if (m_valid && m_wr && m_rd != 5'd0 && m_rd == x_rs1) begin fwd_a = m_fwd; fwd_wait = fwd_wait | m_late; end
        if (m_valid && m_wr && m_rd != 5'd0 && m_rd == x_rs2) begin fwd_b = m_fwd; fwd_wait = fwd_wait | m_late; end
    end

    logic [63:0] alu_res, md_res;
    logic [4:0]  arch_flags, alu_flags;
    logic        br_taken, md_done, x_done;
    omnibus_alu u_alu (
        .inst(x_inst), .pc(x_pc), .rvc(x_rvc), .rs1v(fwd_a), .rs2v(fwd_b), .imm(x_imm),
        .flags_in((m_valid && m_flagwe) ? m_flags : arch_flags),
        .result(alu_res), .flags_out(alu_flags), .branch_taken(br_taken)
    );
    logic md_start;
    assign md_start = x_valid && !x_exc && (x_cls == C_MULDIV) && !fwd_wait;
    omnibus_muldiv u_md (
        .clk(clk), .rst_n(rst_n), .start(md_start), .kill(flush_all || (x_valid && x_ready)),
        .f3(x_inst[14:12]), .is_w(x_inst[3]), .a(fwd_a), .b(fwd_b), .done(md_done), .result(md_res)
    );
    // A CSR write to 0x7C1 in MEM changes the flags a reader in EX would see.
    logic flag_hazard;
    assign flag_hazard = m_valid && (m_cls == C_SYS) && (x_inst[6:0] == 7'b0001011);
    assign x_done  = !fwd_wait && !flag_hazard && ((x_cls != C_MULDIV) || x_exc || md_done);
    assign x_ready = !x_valid || (x_done && m_ready);

    always_comb begin
        redirect    = 1'b0;
        redirect_pc = x_pc + x_imm;
        if (x_valid && x_ready && !x_exc && !flush_all) begin
            if (x_cls == C_JAL)  redirect = 1'b1;
            if (x_cls == C_JALR) begin redirect = 1'b1; redirect_pc = (fwd_a + x_imm) & ~64'd1; end
            if (x_cls == C_BRANCH && br_taken) redirect = 1'b1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_valid <= 1'b0; m_exc <= 1'b0; m_wr <= 1'b0; m_late <= 1'b0; m_flagwe <= 1'b0;
            m_pc <= 64'd0; m_a <= 64'd0; m_b <= 64'd0; m_res <= 64'd0; m_cause <= 64'd0; m_tval <= 64'd0;
            m_raw <= 32'd0; m_rvc <= 1'b0;
            m_inst <= NOP; m_cls <= 5'd0; m_rd <= 5'd0; m_flags <= 5'd0;
        end else if (flush_all) begin
            m_valid <= 1'b0;
        end else if (m_ready) begin
            m_valid  <= x_valid && x_done;
            m_pc     <= x_pc;
            m_inst   <= x_inst;
            m_raw    <= x_raw;
            m_rvc    <= x_rvc;
            m_cls    <= x_cls;
            m_a      <= fwd_a;
            m_b      <= fwd_b;
            m_res    <= (x_cls == C_MULDIV) ? md_res : alu_res;
            m_rd     <= x_rd;
            m_wr     <= x_wr;
            m_late   <= x_late;
            m_flagwe <= x_flagwe;
            m_flags  <= alu_flags;
            m_exc    <= x_exc;
            m_cause  <= x_cause;
            m_tval   <= x_tval;
        end
    end

    // ------------------------------------------------------------------ FP registers
    logic [63:0] fpr1, fpr2, fpr3;
    logic        m_wr_op;
    logic        m_fpmem, fpr_we;              // FLW, FLD, FSW, FSD
    logic [63:0] fpr_wdata;
    assign m_fpmem = (m_cls == C_LOAD || m_cls == C_STORE) && (m_inst[2:0] == 3'b111);
    omnibus_regfile u_fpr (                                            // on a tie the younger write, port 1, wins
        .clk(clk), .rst_n(rst_n), .ra(m_inst[19:15]), .rb(m_inst[24:20]), .rc(m_inst[31:27]), .qa(fpr1), .qb(fpr2), .qc(fpr3),
        .we0(fpu_fwe), .wa0(fpu_tag[4:0]), .wd0(fpu_res), .we1(fpr_we), .wa1(m_inst[11:7]), .wd1(fpr_wdata)
    );

    // ------------------------------------------------------------------ MEM: address path
    logic [2:0]  f3;
    logic [63:0] ea, pa_now;
    logic [3:0]  nbytes;
    logic        half, crosses;
    logic [1:0]  beat;
    logic        is_vmem, is_acc, st_span;
    logic [6:0]  vbytes;
    assign f3      = m_inst[14:12];
    assign ea      = (m_cls == C_AMO || is_vmem) ? m_a : m_res;
    assign is_vmem = (m_cls == C_VLOAD) || (m_cls == C_VSTORE);
    assign nbytes  = 4'd1 << f3[1:0];
    assign crosses = ({1'b0, ea[2:0]} + nbytes) > 4'd8;
    always_comb begin
        if (is_vmem) va_now = {ea[63:5], 5'd0} + {57'd0, beat, 5'd0};
        else         va_now = {ea[63:3], 3'd0} + (half ? 64'd8 : 64'd0);
    end

    assign m_iswr    = (m_cls == C_STORE || m_cls == C_VSTORE || (m_cls == C_AMO && m_inst[31:27] != 5'b00010));
    assign is_acc    = (m_cls == C_LOAD) || (m_cls == C_STORE) || (m_cls == C_AMO) || (is_vmem && vl != 7'd0);
    assign du_need   = m_valid && !m_exc && is_acc;
    assign du_ram_only   = (m_cls == C_AMO) || is_vmem;
    assign du_misaligned = ((ea[2:0] & 3'(nbytes - 4'd1)) != 3'd0);
    assign pa_now    = 64'({du_page, va_now[11:0]});               // meaningful once du_hit
    // Both halves of a store must be known good before the first is let go, so a misaligned store
    // that spans two translated pages goes to the firmware, which emulates it.
    assign st_span   = satp_on && (dpriv != PRV_M) && (m_cls == C_STORE) && ({1'b0, ea[11:0]} + {9'd0, nbytes} > 13'd4096);

    // ------------------------------------------------------------------ store buffer (entry 0 = oldest)
    logic [3:0]   sb_v;
    logic [60:0]  sb_addr [0:3];
    logic [63:0]  sb_data [0:3];
    logic [7:0]   sb_strb [0:3];
    logic         sb_busy;                     // entry 0 is on the bus
    logic         sb_pop, sb_push, sb_empty;
    logic [63:0]  sb_wdata;
    logic [7:0]   sb_wstrb;
    logic [127:0] st_wide;
    logic [15:0]  st_strb;
    logic [7:0]   size_mask;
    assign sb_empty = (sb_v == 4'd0);
    always_comb begin
        case (f3[1:0])
            2'd0:    size_mask = 8'h01;
            2'd1:    size_mask = 8'h03;
            2'd2:    size_mask = 8'h0F;
            default: size_mask = 8'hFF;
        endcase
        st_wide  = {64'd0, m_fpmem ? f_rs2 : m_b} << {ea[2:0], 3'd0};
        st_strb  = {8'd0, size_mask} << ea[2:0];
        sb_wdata = half ? st_wide[127:64] : st_wide[63:0];
        sb_wstrb = half ? st_strb[15:8]   : st_strb[7:0];
    end

    logic       merge_ok, sb_room;
    logic [1:0] merge_idx, free_idx;
    always_comb begin
        merge_ok = 1'b0; merge_idx = 2'd0; free_idx = 2'd0;
        for (int i = 0; i < 4; i = i + 1) begin
            if (sb_v[i]) free_idx = 2'(i + 1);
            if (sb_v[i] && sb_addr[i] == pa_now[63:3] && !(i == 0 && sb_busy) &&
                (!tso_memory_en || i == 3 || !sb_v[(i == 3) ? 3 : i + 1])) begin
                merge_ok = 1'b1; merge_idx = 2'(i);
            end
        end
        sb_room = !sb_pop && (merge_ok || !sb_v[3]);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sb_v <= 4'd0;
            for (int i = 0; i < 4; i = i + 1) begin sb_addr[i] <= 61'd0; sb_data[i] <= 64'd0; sb_strb[i] <= 8'd0; end
        end else if (sb_pop) begin
            sb_v <= {1'b0, sb_v[3:1]};
            for (int i = 0; i < 3; i = i + 1) begin
                sb_addr[i] <= sb_addr[i+1]; sb_data[i] <= sb_data[i+1]; sb_strb[i] <= sb_strb[i+1];
            end
        end else if (sb_push) begin
            if (merge_ok) begin
                for (int b = 0; b < 8; b = b + 1)
                    if (sb_wstrb[b]) sb_data[merge_idx][b*8 +: 8] <= sb_wdata[b*8 +: 8];
                sb_strb[merge_idx] <= sb_strb[merge_idx] | sb_wstrb;
            end else begin
                sb_v[free_idx]    <= 1'b1;
                sb_addr[free_idx] <= pa_now[63:3];
                sb_data[free_idx] <= sb_wdata;
                sb_strb[free_idx] <= sb_wstrb;
            end
        end
    end

    // ------------------------------------------------------------------ MEM: load data
    logic         ld_part, ld_ok;
    logic [63:0]  ld_dword, ld_lo;
    logic [7:0]   ld_need, ld_fwd;
    logic [15:0]  need_wide;
    logic [127:0] ld_pair;
    logic [63:0]  ld_shift, ld_val;
    always_comb begin
        ld_dword  = dc_line[{pa_now[4:3], 6'd0} +: 64];
        ld_fwd    = 8'd0;
        for (int i = 0; i < 4; i = i + 1)
            if (sb_v[i] && sb_addr[i] == pa_now[63:3])
                for (int b = 0; b < 8; b = b + 1)
                    if (sb_strb[i][b]) begin ld_dword[b*8 +: 8] = sb_data[i][b*8 +: 8]; ld_fwd[b] = 1'b1; end
        need_wide = {8'd0, size_mask} << ea[2:0];
        ld_need   = half ? need_wide[15:8] : need_wide[7:0];
        // Under TSO a load that only partly overlaps a waiting store waits for it to drain.
        ld_part   = tso_memory_en && ((ld_fwd & ld_need) != 8'd0) && ((ld_fwd & ld_need) != ld_need);
        ld_ok     = dc_hit && !ld_part;
        ld_pair   = half ? {ld_dword, ld_lo} : {64'd0, ld_dword};
        if (!is_ram(pa_now)) ld_pair = {64'd0, bus_rdata[63:0]};
        ld_shift  = 64'(ld_pair >> {ea[2:0], 3'd0});
        case (f3)
            3'b000:  ld_val = {{56{ld_shift[7]}},  ld_shift[7:0]};
            3'b001:  ld_val = {{48{ld_shift[15]}}, ld_shift[15:0]};
            3'b010:  ld_val = {{32{ld_shift[31]}}, ld_shift[31:0]};
            3'b100:  ld_val = {56'd0, ld_shift[7:0]};
            3'b101:  ld_val = {48'd0, ld_shift[15:0]};
            3'b110:  ld_val = {32'd0, ld_shift[31:0]};
            default: ld_val = ld_shift;
        endcase
    end

    // ------------------------------------------------------------------ vector unit
    logic [6:0]   vl;
    logic [1:0]   vsew;
    logic         vill, vta, vma;
    logic         v_start, v_done, v_ld_we;
    logic [63:0]  v_strb, v_scalar;
    logic [511:0] v_ldata, v_sdata;
    logic [1:0]   veew;
    assign veew   = (f3 == 3'b000) ? 2'd0 : (f3 == 3'b101) ? 2'd1 : (f3 == 3'b110) ? 2'd2 : 2'd3;
    assign vbytes = 7'(vl << veew);
    logic [9:0]   vbytes_full;
    assign vbytes_full = {3'd0, vl} << veew;
    logic [255:0] vst_line;
    logic [31:0]  vst_strb;
    logic         v_last;
    always_comb begin
        v_ldata = '0; v_strb = 64'd0; vst_line = '0; vst_strb = 32'd0;
        for (int j = 0; j < 64; j = j + 1) begin
            logic [6:0] pos;                           // byte position relative to the first line
            pos = {2'd0, ea[4:0]} + 7'(j);
            if (j < vbytes && pos[6:5] == beat) begin
                v_strb[j]            = 1'b1;
                v_ldata[j*8 +: 8]    = bus_rdata[{pos[4:0], 3'd0} +: 8];
                vst_line[{pos[4:0], 3'd0} +: 8] = v_sdata[j*8 +: 8];
                vst_strb[pos[4:0]]   = 1'b1;
            end
        end
        v_last = ({3'd0, beat, 5'd0} + 10'd32) >= ({5'd0, ea[4:0]} + {3'd0, vbytes});
    end
    // vfmv.s.f, vfmv.v.f and vfmerge take an FP register; a single that is not NaN-boxed reads as NaN
    logic         is_opfvf;
    logic [63:0]  v_scalar_in, f_rs1, f_rs2, f_rs3;
    assign f_rs1       = (fpu_fwe && fpu_tag[4:0] == m_inst[19:15]) ? fpu_res : fpr1;
    assign f_rs2       = (fpu_fwe && fpu_tag[4:0] == m_inst[24:20]) ? fpu_res : fpr2;
    assign f_rs3       = (fpu_fwe && fpu_tag[4:0] == m_inst[31:27]) ? fpu_res : fpr3;
    assign is_opfvf    = (m_inst[6:0] == 7'b1010111) && (f3 == 3'b101);
    assign v_scalar_in = !is_opfvf ? m_a : (vsew == 2'd2 && f_rs1[63:32] != 32'hFFFF_FFFF) ? 64'h7FC0_0000 : f_rs1;

    logic [511:0] vs1_data, vs2_data, vfp_wdata, vfp_wmask;
    logic         vfp_we;
    omnibus_vector_unit u_vec (
        .clk(clk), .rst_n(rst_n), .alu_start(v_start), .alu_done(v_done), .inst(m_inst), .rs1_in(v_scalar_in), .sew(vsew), .vl(vl),
        .scalar_out(v_scalar), .ld_we(v_ld_we), .ld_strb(v_strb), .ld_data(v_ldata), .st_data(v_sdata),
        .vs1_data(vs1_data), .vs2_data(vs2_data), .fp_we(vfp_we), .fp_wdata(vfp_wdata), .fp_wmask(vfp_wmask),
        .guest_isa(guest_isa), .guest_vreg_idx(guest_vreg_idx), .guest_vreg_we(guest_vreg_we),
        .guest_vreg_wdata(guest_vreg_wdata), .guest_vreg_rdata(guest_vreg_rdata)
    );

    // ------------------------------------------------------------------ floating point
    logic [2:0]  frm;
    logic [4:0]  fflags, fpu_flags;
    logic        fpu_start, fpu_ready, fpu_issue, fpu_done, fpu_early, fpu_busy, fpu_fwe, fp_uses_rm, fp_rm_bad;
    logic [5:0]  fpu_tag;                                // {vector element, scalar destination}
    logic [63:0] fpu_eres;
    logic [4:0]  fpu_eflags;
    logic [2:0]  fp_rm;
    logic [31:0] fpu_op;
    logic [63:0] fpu_a, fpu_b, fpu_c, fpu_x, fpu_res;
    logic [4:0]  ve;                                     // next vector element to send
    logic [3:0]  vr;                                     // next vector element to come back
    logic [63:0] e_s2, e_s1, e_d;
    logic        v_dbl, v_cmp, v_cmp_not, ve_last;
    logic [5:0]  vf6;
    assign vf6     = m_inst[31:26];
    assign v_dbl   = (vsew == 2'd3);
    assign ve_last = ({3'd0, vr} + 7'd1 == vl);
    assign v_cmp   = (vf6[5:3] == 3'b011);
    assign v_cmp_not = (vf6 == 6'b011100);               // vmfne = not vmfeq

    always_comb begin
        if (v_dbl) begin
            e_s2 = vs2_data[{ve[2:0], 6'd0} +: 64];
            e_s1 = vs1_data[{ve[2:0], 6'd0} +: 64];
            e_d  = v_sdata[{ve[2:0], 6'd0} +: 64];
        end else begin
            e_s2 = {32'hFFFF_FFFF, vs2_data[{ve[3:0], 5'd0} +: 32]};
            e_s1 = {32'hFFFF_FFFF, vs1_data[{ve[3:0], 5'd0} +: 32]};
            e_d  = {32'hFFFF_FFFF, v_sdata[{ve[3:0], 5'd0} +: 32]};
        end
        if (f3[2]) e_s1 = f_rs1;
    end

    // Operands and, for vectors, the equivalent scalar instruction. Quiet when no FP is in MEM.
    always_comb begin
        fpu_op = 32'd0; fpu_a = 64'd0; fpu_b = 64'd0; fpu_c = 64'd0; fpu_x = 64'd0;
        if (m_valid && m_cls == C_FP) begin
            fpu_op = m_inst; fpu_a = f_rs1; fpu_b = f_rs2; fpu_c = f_rs3; fpu_x = m_a;
        end else if (m_valid && m_cls == C_VFP) begin
            fpu_op = {5'b00000, 1'b0, v_dbl, 5'd0, 5'd0, 3'b000, 5'd0, 7'b1010011};
            fpu_a = e_s2; fpu_b = e_s1; fpu_x = v_dbl ? e_s2 : {32'd0, e_s2[31:0]};
            case (vf6)
                6'b000010: fpu_op[31:27] = 5'b00001;
                6'b100111: begin fpu_op[31:27] = 5'b00001; fpu_a = e_s1; fpu_b = e_s2; end           // vfrsub
                6'b100100: fpu_op[31:27] = 5'b00010;
                6'b100000: fpu_op[31:27] = 5'b00011;
                6'b100001: begin fpu_op[31:27] = 5'b00011; fpu_a = e_s1; fpu_b = e_s2; end           // vfrdiv
                6'b000100: fpu_op[31:27] = 5'b00101;
                6'b000110: begin fpu_op[31:27] = 5'b00101; fpu_op[14:12] = 3'b001; end
                6'b001000, 6'b001001, 6'b001010: begin fpu_op[31:27] = 5'b00100; fpu_op[14:12] = {1'b0, vf6[1:0]}; end
                6'b011000, 6'b011100: begin fpu_op[31:27] = 5'b10100; fpu_op[14:12] = 3'b010; end    // eq, ne
                6'b011001: fpu_op[31:27] = 5'b10100;                                                 // le
                6'b011011: begin fpu_op[31:27] = 5'b10100; fpu_op[14:12] = 3'b001; end               // lt
                6'b011101: begin fpu_op[31:27] = 5'b10100; fpu_op[14:12] = 3'b001; fpu_a = e_s1; fpu_b = e_s2; end   // gt
                6'b011111: begin fpu_op[31:27] = 5'b10100; fpu_a = e_s1; fpu_b = e_s2; end           // ge
                6'b010011: begin fpu_op[31:27] = m_inst[19] ? 5'b11100 : 5'b01011; fpu_op[14:12] = {2'b00, m_inst[19]}; end   // class, sqrt
                6'b010010: begin                                                                     // vfcvt: vs1 = {rtz, to-float, signed}
                    fpu_op[31:27] = m_inst[16] ? 5'b11010 : 5'b11000;
                    if (m_inst[17]) fpu_op[31:27] = 5'b11000;
                    fpu_op[24:20] = {3'd0, v_dbl, !m_inst[15]};
                end
                6'b101000, 6'b101001, 6'b101010, 6'b101011,
                6'b101100, 6'b101101, 6'b101110, 6'b101111: begin
                    fpu_a = e_s1;
                    fpu_b = vf6[2] ? e_s2 : e_d;
                    fpu_c = vf6[2] ? e_d : e_s2;
                    case (vf6[1:0])
                        2'b00:   fpu_op[6:0] = 7'b1000011;       //  ab + c
                        2'b01:   fpu_op[6:0] = 7'b1001111;       // -ab - c
                        2'b10:   fpu_op[6:0] = 7'b1000111;       //  ab - c
                        default: fpu_op[6:0] = 7'b1001011;       // -ab + c
                    endcase
                end
                default: ;
            endcase
        end
        // rounding mode: the instruction's own, or frm
        fp_rm = frm;
        if (m_cls == C_FP && f3 != 3'b111) fp_rm = f3;
        if (m_cls == C_VFP && vf6 == 6'b010010 && m_inst[17]) fp_rm = 3'b001;                         // .rtz
        fp_uses_rm = (m_cls == C_VFP) || (m_inst[6:4] == 3'b100) ||
                     !(m_inst[31:27] == 5'b00100 || m_inst[31:27] == 5'b00101 || m_inst[31:27] == 5'b10100 || m_inst[31:28] == 4'b1110 ||
                       m_inst[31:27] == 5'b11110);
        fp_rm_bad  = fp_uses_rm && ((fp_rm > 3'b100) || (m_cls == C_VFP && frm > 3'b100));
    end
    assign fpu_issue = fpu_start && fpu_ready;
    assign fpu_fwe   = fpu_done && !fpu_tag[5];
    omnibus_fpu #(.TAGW(6)) u_fpu (
        .clk(clk), .rst_n(rst_n), .valid_i(fpu_start), .ready_o(fpu_ready),
        .early_i(m_cls == C_FP && m_wr_op), .tag_i({m_cls == C_VFP, m_inst[11:7]}), .op_i(fpu_op), .rm_i(fp_rm),
        .a_i(fpu_a), .b_i(fpu_b), .c_i(fpu_c), .x_i(fpu_x),
        .valid_o(fpu_done), .tag_o(fpu_tag), .result_o(fpu_res), .flags_o(fpu_flags),
        .early_valid_o(fpu_early), .early_result_o(fpu_eres), .early_flags_o(fpu_eflags), .busy_o(fpu_busy)
    );

    // FP registers with a result on its way. An instruction that reads or writes one waits in MEM;
    // a result that arrives this cycle can be read this cycle.
    logic [31:0] fbusy, fbusy_now;
    logic        fr1, fr2, fr3, fwr, fp_wait, is_fma;
    assign is_fma    = (m_inst[6:4] == 3'b100);
    assign fbusy_now = fbusy & ~(fpu_fwe ? (32'd1 << fpu_tag[4:0]) : 32'd0);
    assign fr1 = (m_cls == C_FP && (is_fma || !(m_inst[31:27] == 5'b11010 || m_inst[31:27] == 5'b11110))) ||
                 (m_cls == C_VFP && f3[2]) || (m_cls == C_VALU && is_opfvf);
    assign fr2 = (m_cls == C_FP && (is_fma || m_inst[31:30] == 2'b00 || m_inst[31:27] == 5'b10100)) || (m_cls == C_STORE && m_fpmem);
    assign fr3 = (m_cls == C_FP) && is_fma;
    assign fwr = (m_cls == C_FP && !m_wr_op) || (m_cls == C_LOAD && m_fpmem) || (m_cls == C_VALU && f3 == 3'b001);
    assign fp_wait = (fr1 && fbusy_now[m_inst[19:15]]) || (fr2 && fbusy_now[m_inst[24:20]]) ||
                     (fr3 && fbusy_now[m_inst[31:27]]) || (fwr && fbusy_now[m_inst[11:7]]);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) fbusy <= 32'd0;
        else        fbusy <= fbusy_now | ((fpu_issue && m_cls == C_FP && !m_wr_op) ? (32'd1 << m_inst[11:7]) : 32'd0);
    end

    // Elements collect here, so a destination that overlaps a source is safe.
    logic [511:0] vfp_buf;
    always_comb begin
        vfp_wdata = vfp_buf;
        vfp_wmask = '0;
        if (v_cmp)      vfp_wdata[{5'd0, vr}] = fpu_res[0] ^ v_cmp_not;
        else if (v_dbl) vfp_wdata[{vr[2:0], 6'd0} +: 64] = fpu_res;
        else            vfp_wdata[{vr, 5'd0} +: 32] = fpu_res[31:0];
        for (int k = 0; k < 16; k = k + 1)
            if (k < vl) begin
                if (v_cmp)      vfp_wmask[k] = 1'b1;
                else if (v_dbl) begin if (k < 8) vfp_wmask[(k % 8) * 64 +: 64] = '1; end
                else            vfp_wmask[k * 32 +: 32] = '1;
            end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin ve <= 5'd0; vr <= 4'd0; vfp_buf <= '0; end
        else if (trap || m_ready) begin ve <= 5'd0; vr <= 4'd0; end
        else if (m_cls == C_VFP) begin
            if (fpu_issue) ve <= ve + 5'd1;
            if (fpu_done && fpu_tag[5]) begin vr <= vr + 4'd1; vfp_buf <= vfp_wdata; end
        end
    end

    // vset{i}vl{i}
    logic [63:0] vs_avl, vs_type;
    logic [7:0]  vs_max, vs_new;
    logic        vs_bad;
    always_comb begin
        if (!m_inst[31])                  vs_type = {53'd0, m_inst[30:20]};
        else if (m_inst[31:30] == 2'b11)  vs_type = {54'd0, m_inst[29:20]};
        else                              vs_type = m_b;
        vs_bad = (vs_type[63:8] != 56'd0) || vs_type[5] || (vs_type[2:0] != 3'd0);
        vs_max = 8'd64 >> vs_type[4:3];
        if (m_inst[31:30] == 2'b11)       vs_avl = {59'd0, m_inst[19:15]};
        else if (m_inst[19:15] != 5'd0)   vs_avl = m_a;
        else if (m_rd != 5'd0)            vs_avl = 64'hFFFF_FFFF_FFFF_FFFF;
        else                              vs_avl = {57'd0, vl};
        vs_new = (vs_avl > {56'd0, vs_max}) ? vs_max : vs_avl[7:0];
        if (vs_bad) vs_new = 8'd0;
    end

    // ------------------------------------------------------------------ CSRs
    logic        mie_g, mpie, sie_g, spie, spp, ms_tvm, ms_tw, ms_tsr, ssip, stip, seip;
    logic        retired;
    logic [63:0] medeleg, mideleg, stvec, sscratch, sepc, scause, stval, mstatus_rd, csr_base;
    logic [31:0] mcounteren, scounteren;
    logic [1:0]  ms_vs, ms_fs;
    logic [63:0] mie, mip, mtvec, mscratch, mepc, mcause, mtval, mcycle, minstret;
    logic [63:0] csr_rd, csr_wd, csr_src, ext_rd;
    logic [11:0] csr_a;
    logic        csr_ok, csr_we, is_csr;
    assign csr_a  = m_inst[31:20];
    assign is_csr = (m_cls == C_SYS) && (f3 != 3'b000);
    assign mip    = {52'd0, irq_external, 1'b0, seip | irq_s_external, 1'b0, irq_timer, 1'b0, stip, 1'b0, irq_software, 1'b0, ssip, 1'b0};
    assign mstatus_rd = {ms_fs == 2'b11 || ms_vs == 2'b11, 27'd0, 4'b1010, 9'd0, ms_tsr, ms_tw, ms_tvm, ms_mxr, ms_sum, ms_mprv,
                         2'b00, ms_fs, ms_mpp, ms_vs, spp, mpie, 1'b0, spie, 1'b0, mie_g, 1'b0, sie_g, 1'b0};
    localparam logic [63:0] SSTATUS = 64'h8000_0003_000C_6722;
    always_comb begin
        csr_ok = 1'b1;
        case (csr_a)
            12'h300: csr_rd = mstatus_rd;
            12'h301: csr_rd = 64'h8000_0000_0094_112D;            // RV64 A C D F I M S U X
            12'h302: csr_rd = medeleg;
            12'h303: csr_rd = mideleg;
            12'h306: csr_rd = {32'd0, mcounteren};
            12'h100: csr_rd = mstatus_rd & SSTATUS;
            12'h104: csr_rd = mie & mideleg;
            12'h105: csr_rd = stvec;
            12'h106: csr_rd = {32'd0, scounteren};
            12'h140: csr_rd = sscratch;
            12'h141: csr_rd = sepc;
            12'h142: csr_rd = scause;
            12'h143: csr_rd = stval;
            12'h144: csr_rd = mip & mideleg;
            12'h180: begin csr_rd = {satp_on, 19'd0, satp_ppn}; csr_ok = !(priv == PRV_S && ms_tvm); end
            12'h304: csr_rd = mie;
            12'h305: csr_rd = mtvec;
            12'h340: csr_rd = mscratch;
            12'h341: csr_rd = mepc;
            12'h342: csr_rd = mcause;
            12'h343: csr_rd = mtval;
            12'h344: csr_rd = mip;
            12'h320, 12'hF11, 12'hF12, 12'hF13, 12'hF15: csr_rd = 64'd0;
            12'hF14: csr_rd = HART_ID;
            12'hB00, 12'hC00: csr_rd = mcycle;
            12'hB02, 12'hC02: csr_rd = minstret;
            12'hC01: csr_rd = mtime;
            12'h7C0, 12'h7C1, 12'h5C0: csr_rd = ext_rd;
            12'h800, 12'h801: begin csr_rd = ext_rd; csr_ok = (priv != PRV_U) || xo_user; end
            12'h7A0: csr_rd = {63'd0, tselect};
            12'h7A1: csr_rd = {4'd2, 53'd0, tcfg[tselect][5], 1'b0, tcfg[tselect][4:0]};      // mcontrol: exact address, breakpoint exception
            12'h7A2: csr_rd = tdata2[tselect];
            12'h7A4: csr_rd = 64'd4;                              // tinfo: type 2 only
            12'h3A0, 12'h3A2, 12'h3B0, 12'h3B1, 12'h3B2, 12'h3B3, 12'h3B4, 12'h3B5, 12'h3B6, 12'h3B7, 12'h3B8, 12'h3B9,
            12'h3BA, 12'h3BB, 12'h3BC, 12'h3BD, 12'h3BE, 12'h3BF: csr_rd = pmp_rd;
            12'h001: begin csr_rd = {59'd0, fflags}; csr_ok = (ms_fs != 2'b00); end
            12'h002: begin csr_rd = {61'd0, frm}; csr_ok = (ms_fs != 2'b00); end
            12'h003: begin csr_rd = {56'd0, frm, fflags}; csr_ok = (ms_fs != 2'b00); end
            12'h008: csr_rd = 64'd0;                              // vstart is always 0
            12'hC20: csr_rd = {57'd0, vl};
            12'hC21: csr_rd = {vill, 55'd0, vma, vta, 1'b0, vsew, 3'd0};
            12'hC22: csr_rd = 64'd64;
            default: begin
                csr_rd = 64'd0;                                   // the other performance counters read 0
                csr_ok = (csr_a[4:0] > 5'd2) && (csr_a[11:5] == 7'b1011000 || csr_a[11:5] == 7'b1100000 || csr_a[11:5] == 7'b0011001);
            end
        endcase
        if (csr_a[9:8] > priv) csr_ok = 1'b0;
        if (csr_a[11:5] == 7'b1100000 && priv != PRV_M &&
            (!mcounteren[csr_a[4:0]] || (priv == PRV_U && !scounteren[csr_a[4:0]]))) csr_ok = 1'b0;
        // SEIP has a software bit and a wire: read-modify-write must see only the software bit
        csr_base = csr_rd;
        if (csr_a == 12'h344) csr_base[9] = seip;
        if ((csr_a == 12'h008 || csr_a[11:2] == 10'h308) && ms_vs == 2'b00) csr_ok = 1'b0;   // vstart, vl, vtype, vlenb
        csr_src = f3[2] ? {59'd0, m_inst[19:15]} : m_a;
        case (f3[1:0])
            2'b01:   csr_wd = csr_src;
            2'b10:   csr_wd = csr_base | csr_src;
            default: csr_wd = csr_base & ~csr_src;
        endcase
    end
    logic csr_writes;
    assign csr_writes = is_csr && (f3[1:0] == 2'b01 || m_inst[19:15] != 5'd0);

    logic       xo_user;
    logic       tselect, trig_x, trig_d;
    logic [5:0] tcfg [0:1];                                       // M S U execute store load
    logic [63:0] tdata2 [0:1];
    omnibus_isa_ext u_ext (
        .clk(clk), .rst_n(rst_n), .user_mode(priv == PRV_U), .user_enable(xo_user), .csr_we(csr_we), .flag_update_en(m_valid && m_done && m_flagwe),
        .csr_addr(csr_a), .csr_wdata(csr_wd), .csr_rdata(ext_rd), .alu_flags(m_flags),
        .shadow_flags(arch_flags), .tso_mode_active(tso_memory_en)
    );
    assign shadow_flags_out = arch_flags;

    // ------------------------------------------------------------------ MEM: control
    logic        started;                      // this instruction has already touched the bus or moved on
    logic        d_req, d_pend, d_ack;         // data-side request to the bus arbiter below
    logic [2:0]  d_kind;
    logic        irq_any, take_irq, trap, exc_now, is_mret, is_sret, is_sfence, to_s, dx_stall;
    logic [63:0] irq_pend, trap_cause, trap_tval, late_val, dx_cause;
    assign dx_cause = (du_kind == 2'd0) ? (m_iswr ? 64'd15 : 64'd13) : (du_kind == 2'd1) ? (m_iswr ? 64'd7 : 64'd5) :
                      (du_kind == 2'd2) ? 64'd24 : (m_iswr ? 64'd6 : 64'd4);
    // Interrupts for M mode come before those delegated to S mode.
    always_comb begin
        irq_pend = 64'd0;
        if (priv != PRV_M || mie_g) irq_pend = mie & mip & ~mideleg;
        if (irq_pend == 64'd0 && (priv == PRV_U || (priv == PRV_S && sie_g))) irq_pend = mie & mip & mideleg;
    end
    assign irq_any  = ((mie & mip) != 64'd0);
    // WFI finishes first, so mepc is the instruction after it.
    assign take_irq = m_valid && (irq_pend != 64'd0) && !started && !d_pend && (m_inst != 32'h1050_0073);
    assign is_mret   = (m_inst == 32'h3020_0073);
    assign is_sret   = (m_inst == 32'h1020_0073);
    assign is_sfence = (m_inst[31:25] == 7'b0001001) && (f3 == 3'b000);
    assign dx_stall  = du_need && !du_hit;                       // on the slow path, or about to fault
    assign to_s      = (priv != PRV_M) && (trap_cause[63] ? mideleg[trap_cause[5:0]] : medeleg[trap_cause[5:0]]);

    // Debug triggers. In M and S mode they fire only with interrupts on, so that one inside the
    // breakpoint handler itself cannot loop.
    always_comb begin
        trig_x = 1'b0; trig_d = 1'b0;
        for (int k = 0; k < 2; k = k + 1)
            if ((priv == PRV_M && tcfg[k][5] && mie_g) || (priv == PRV_S && tcfg[k][4] && (sie_g || !medeleg[3])) || (priv == PRV_U && tcfg[k][3])) begin
                if (tcfg[k][2] && m_pc == tdata2[k]) trig_x = 1'b1;
                if (is_acc && ea == tdata2[k] && ((tcfg[k][1] && m_iswr) || (tcfg[k][0] && !m_iswr) || (tcfg[k][0] && m_cls == C_AMO))) trig_d = 1'b1;
            end
    end

    always_comb begin
        exc_now = m_exc; trap_cause = m_cause; trap_tval = m_tval;
        if (trig_x || (trig_d && !m_exc)) begin
            exc_now = 1'b1; trap_cause = 64'd3; trap_tval = trig_x ? m_pc : ea;
        end else if (!m_exc) begin
            case (m_cls)
                C_XOMNI: if (priv == PRV_U && !xo_user) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                C_LOAD, C_STORE: begin
                    if (m_fpmem && ms_fs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                    else if (st_span) begin exc_now = 1'b1; trap_cause = 64'd6; trap_tval = ea; end
                    else begin exc_now = du_fault; trap_cause = dx_cause; trap_tval = half ? va_now : ea; end
                end
                C_AMO: begin
                    trap_tval = ea;
                    if ((ea[2:0] & 3'(nbytes - 4'd1)) != 3'd0) begin
                        exc_now = 1'b1; trap_cause = (m_inst[31:27] == 5'b00010) ? 64'd4 : 64'd6;
                    end else begin exc_now = du_fault; trap_cause = dx_cause; end
                end
                C_VLOAD, C_VSTORE: begin
                    if (vill || vbytes_full > 10'd64 || ms_vs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                    else begin exc_now = du_fault; trap_cause = dx_cause; trap_tval = (beat == 2'd0) ? ea : va_now; end
                end
                C_VSET: if (ms_vs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                C_FP: if (ms_fs == 2'b00 || fp_rm_bad) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                C_VFP: if (vill || !vsew[1] || ms_vs == 2'b00 || ms_fs == 2'b00 || fp_rm_bad) begin
                    exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw};
                end
                C_VALU: if (vill || ms_vs == 2'b00 || (f3[1:0] == 2'b01 && (ms_fs == 2'b00 || !vsew[1]))) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw}; end
                C_SYS: begin
                    if (is_csr) begin
                        if (!csr_ok || (csr_writes && csr_a[11:10] == 2'b11)) begin
                            exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw};
                        end
                    end else if (m_inst[31:20] == 12'h000) begin exc_now = 1'b1; trap_cause = {60'd0, 2'b10, priv}; trap_tval = 64'd0; end
                    else if (m_inst[31:20] == 12'h001) begin exc_now = 1'b1; trap_cause = 64'd3; trap_tval = m_pc; end
                    else if ((is_mret && priv != PRV_M) || (is_sret && (priv == PRV_U || (priv == PRV_S && ms_tsr))) ||
                             (is_sfence && (priv == PRV_U || (priv == PRV_S && ms_tvm))) ||
                             (m_inst == 32'h1050_0073 && (priv == PRV_U || (priv == PRV_S && ms_tw)))) begin
                        exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_raw};
                    end
                end
                default: ;
            endcase
        end
        if (take_irq) begin
            trap_tval  = 64'd0;
            trap_cause = 64'h8000_0000_0000_0005;
            if (irq_pend[1])  trap_cause = 64'h8000_0000_0000_0001;
            if (irq_pend[9])  trap_cause = 64'h8000_0000_0000_0009;
            if (irq_pend[7])  trap_cause = 64'h8000_0000_0000_0007;
            if (irq_pend[3])  trap_cause = 64'h8000_0000_0000_0003;
            if (irq_pend[11]) trap_cause = 64'h8000_0000_0000_000B;
        end
    end
    // FP operations whose result goes to an integer register
    assign m_wr_op = (m_inst[6:0] == 7'b1010011) && (m_inst[31:27] == 5'b10100 || m_inst[31:27] == 5'b11000 || m_inst[31:27] == 5'b11100);
    assign trap = m_valid && !d_pend && (take_irq || exc_now);

    always_comb begin
        m_done = 1'b1; d_req = 1'b0; d_kind = K_LINE; sb_push = 1'b0;
        v_start = 1'b0; v_ld_we = 1'b0; late_val = m_res;
        fpu_start = 1'b0; vfp_we = 1'b0; fpr_we = 1'b0; fpr_wdata = ld_val;
        if (m_valid && !trap && (fp_wait || dx_stall)) m_done = 1'b0;
        else if (m_valid && !trap) begin
            case (m_cls)
                C_LOAD: begin
                    late_val = ld_val;
                    if (is_ram(pa_now)) begin
                        d_req  = !dc_hit && !d_pend;
                        m_done = ld_ok && (half || !crosses);
                    end else begin
                        d_req  = sb_empty && !d_pend; d_kind = K_IOR;
                        m_done = d_ack;
                    end
                    fpr_we    = m_fpmem && m_done;
                    fpr_wdata = f3[0] ? ld_val : {32'hFFFF_FFFF, ld_val[31:0]};
                end
                C_FP: begin
                    fpu_start = !started;
                    m_done    = m_wr_op ? fpu_early : fpu_ready;
                    late_val  = fpu_eres;
                end
                C_VFP: if (vl != 7'd0) begin
                    fpu_start = ({2'd0, ve} != vl);
                    m_done    = fpu_done && fpu_tag[5] && ve_last;
                    vfp_we    = m_done;
                end
                C_STORE: begin
                    if (is_ram(pa_now)) begin
                        sb_push = sb_room;
                        m_done  = sb_room && (half || !crosses);
                    end else begin
                        d_req  = sb_empty && !d_pend; d_kind = K_IOW;
                        m_done = d_ack;
                    end
                end
                C_AMO: begin
                    d_req  = sb_empty && !d_pend;
                    d_kind = (m_inst[31:27] == 5'b00010) ? K_LR : (m_inst[31:27] == 5'b00011) ? K_SC : K_AMO;
                    m_done = d_ack;
                    late_val = bus_rdata[63:0];
                end
                C_FENCE, C_FENCEI: m_done = sb_empty;
                C_VSET: late_val = {56'd0, vs_new};
                C_VLOAD, C_VSTORE: begin
                    if (vl != 7'd0) begin
                        d_req   = sb_empty && !d_pend;
                        d_kind  = (m_cls == C_VSTORE) ? K_WRITE : K_LINE;
                        v_ld_we = d_ack && (m_cls == C_VLOAD);
                        m_done  = d_ack && v_last;
                    end
                end
                C_VALU: begin
                    late_val = v_scalar;
                    v_start   = 1'b1;
                    m_done    = v_done;
                    fpr_we    = v_done && (f3 == 3'b001);                                            // vfmv.f.s
                    fpr_wdata = (vsew == 2'd3) ? v_scalar : {32'hFFFF_FFFF, v_scalar[31:0]};
                end
                C_SYS: begin
                    late_val = csr_rd;
                    if (is_csr && (csr_a == 12'h7C0 || csr_a == 12'h800)) m_done = sb_empty;     // switch ordering on an empty buffer
                    if (is_csr && (csr_a == 12'hB02 || csr_a == 12'hC02)) m_done = !retired;
                    if (is_sfence || (is_csr && csr_a == 12'h180)) m_done = sb_empty;
                    if (is_csr && (csr_a == 12'h001 || csr_a == 12'h003)) m_done = !fpu_busy;   // flags still to come
                    if (m_inst == 32'h1050_0073) m_done = irq_any;         // wfi
                end
                default: ;
            endcase
        end
    end
    assign csr_we  = m_valid && !trap && m_done && csr_writes;
    assign m_ready = !m_valid || (m_done && !trap);

    always_comb begin
        flush_all = 1'b0; vm_flush = 1'b0; flush_pc = m_pc + (m_rvc ? 64'd2 : 64'd4);
        if (trap) begin
            flush_all = 1'b1;
            flush_pc  = {to_s ? stvec[63:2] : mtvec[63:2], 2'b00};
            if (take_irq && (to_s ? stvec[0] : mtvec[0])) flush_pc = flush_pc + {58'd0, trap_cause[3:0], 2'b00};
        end else if (m_valid && m_done && m_cls == C_SYS && is_mret) begin
            flush_all = 1'b1; flush_pc = mepc;
        end else if (m_valid && m_done && m_cls == C_SYS && is_sret) begin
            flush_all = 1'b1; flush_pc = sepc;
        end else if (m_valid && m_done && ((m_cls == C_SYS && is_sfence) || (csr_we && csr_a == 12'h180))) begin
            flush_all = 1'b1; vm_flush = 1'b1;                    // refetch under the new translation
        end else if (m_valid && m_done && (m_cls == C_FENCEI || (csr_we && pmp_hit))) begin
            flush_all = 1'b1;
        end
    end
    // Retiring MRET / FENCE.I flushes younger work but must itself leave MEM.
    assign smc_trap_valid = trap && !take_irq && (trap_cause == 64'd24);
    assign smc_trap_gpa   = 64'({du_fpage, trap_tval[11:0]});

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            half <= 1'b0; beat <= 2'd0; started <= 1'b0; ld_lo <= 64'd0;
        end else if (trap || m_ready) begin
            half <= 1'b0; beat <= 2'd0; started <= 1'b0;
        end else begin
            if (!dx_stall && !fp_wait && m_cls == C_LOAD && is_ram(pa_now) && ld_ok && crosses && !half) begin
                half <= 1'b1; ld_lo <= ld_dword; started <= 1'b1;
            end
            if (m_cls == C_STORE && sb_push && crosses && !half) begin half <= 1'b1; started <= 1'b1; end
            if (fpu_issue || v_start) started <= 1'b1;
            if (is_vmem && d_ack) begin beat <= beat + 2'd1; started <= 1'b1; end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            priv <= PRV_M; ms_mpp <= PRV_U; ms_mprv <= 1'b0; ms_sum <= 1'b0; ms_mxr <= 1'b0; ms_tvm <= 1'b0; ms_tw <= 1'b0; ms_tsr <= 1'b0;
            sie_g <= 1'b0; spie <= 1'b0; spp <= 1'b0; ssip <= 1'b0; stip <= 1'b0; seip <= 1'b0; satp_on <= 1'b0; satp_ppn <= 44'd0;
            medeleg <= 64'd0; mideleg <= 64'd0; stvec <= 64'd0; sscratch <= 64'd0; sepc <= 64'd0; scause <= 64'd0; stval <= 64'd0;
            mcounteren <= 32'd0; scounteren <= 32'd0; tselect <= 1'b0;
            retired <= 1'b0;
            tcfg[0] <= 6'd0; tcfg[1] <= 6'd0; tdata2[0] <= 64'd0; tdata2[1] <= 64'd0;
            mie_g <= 1'b0; mpie <= 1'b0; ms_vs <= 2'b00; ms_fs <= 2'b00; frm <= 3'd0; fflags <= 5'd0; mie <= 64'd0; mtvec <= 64'd0; mscratch <= 64'd0;
            mepc <= 64'd0; mcause <= 64'd0; mtval <= 64'd0; mcycle <= 64'd0; minstret <= 64'd0;
            vl <= 7'd0; vsew <= 2'd0; vill <= 1'b1; vta <= 1'b0; vma <= 1'b0;
        end else begin
            mcycle <= mcycle + 64'd1;
            // counted one cycle late; a CSR access to minstret waits for the count to settle
            retired <= m_valid && m_done && !trap && !(csr_we && csr_a == 12'hB02);
            if (retired) minstret <= minstret + 64'd1;
            if (trap && to_s) begin
                sepc <= m_pc; scause <= trap_cause; stval <= trap_tval; spie <= sie_g; sie_g <= 1'b0; spp <= priv[0]; priv <= PRV_S;
            end else if (trap) begin
                mepc <= m_pc; mcause <= trap_cause; mtval <= trap_tval; mpie <= mie_g; mie_g <= 1'b0; ms_mpp <= priv; priv <= PRV_M;
            end else if (m_valid && m_done && m_cls == C_SYS && is_mret) begin
                mie_g <= mpie; mpie <= 1'b1; priv <= ms_mpp; ms_mpp <= PRV_U;
                if (ms_mpp != PRV_M) ms_mprv <= 1'b0;
            end else if (m_valid && m_done && m_cls == C_SYS && is_sret) begin
                sie_g <= spie; spie <= 1'b1; priv <= {1'b0, spp}; spp <= 1'b0; ms_mprv <= 1'b0;
            end else if (csr_we) begin
                case (csr_a)
                    12'h100, 12'h300: begin
                        sie_g <= csr_wd[1]; spie <= csr_wd[5]; spp <= csr_wd[8]; ms_vs <= csr_wd[10:9]; ms_fs <= csr_wd[14:13];
                        ms_sum <= csr_wd[18]; ms_mxr <= csr_wd[19];
                        if (csr_a[9]) begin
                            mie_g <= csr_wd[3]; mpie <= csr_wd[7]; ms_mprv <= csr_wd[17];
                            ms_tvm <= csr_wd[20]; ms_tw <= csr_wd[21]; ms_tsr <= csr_wd[22];
                            if (csr_wd[12:11] != 2'b10) ms_mpp <= csr_wd[12:11];
                        end
                    end
                    12'h302: medeleg    <= csr_wd & 64'hB3FF;      // not ecall from M, not the watch trap
                    12'h303: mideleg    <= csr_wd & 64'h222;
                    12'h306: mcounteren <= csr_wd[31:0];
                    12'h106: scounteren <= csr_wd[31:0];
                    12'h104: mie        <= (mie & ~mideleg) | (csr_wd & mideleg);
                    12'h344: begin ssip <= csr_wd[1]; stip <= csr_wd[5]; seip <= csr_wd[9]; end
                    12'h144: if (mideleg[1]) ssip <= csr_wd[1];
                    12'h105: stvec      <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                    12'h140: sscratch   <= csr_wd;
                    12'h141: sepc       <= {csr_wd[63:1], 1'b0};
                    12'h142: scause     <= csr_wd;
                    12'h143: stval      <= csr_wd;
                    12'h180: if (csr_wd[62:60] == 3'd0) begin satp_on <= csr_wd[63]; satp_ppn <= csr_wd[43:0]; end   // Bare or Sv39
                    12'h001: begin fflags <= csr_wd[4:0]; ms_fs <= 2'b11; end
                    12'h002: begin frm <= csr_wd[2:0]; ms_fs <= 2'b11; end
                    12'h003: begin {frm, fflags} <= csr_wd[7:0]; ms_fs <= 2'b11; end
                    12'h304: mie      <= csr_wd & 64'hAAA;
                    12'h305: mtvec    <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                    12'h340: mscratch <= csr_wd;
                    12'h341: mepc     <= {csr_wd[63:1], 1'b0};
                    12'h342: mcause   <= csr_wd;
                    12'h343: mtval    <= csr_wd;
                    12'h7A0: tselect <= csr_wd[0];
                    12'h7A1: tcfg[tselect] <= {csr_wd[6], csr_wd[4:0]};
                    12'h7A2: tdata2[tselect] <= csr_wd;
                    12'hB00: mcycle   <= csr_wd;
                    12'hB02: minstret <= csr_wd;
                    default: ;
                endcase
            end
            if (fpu_done || fpu_early) fflags <= fflags | (fpu_done ? fpu_flags : 5'd0) | (fpu_early ? fpu_eflags : 5'd0);
            if (fpu_issue) ms_fs <= 2'b11;
            if (fpr_we) ms_fs <= 2'b11;
            if (vfp_we || v_done || v_ld_we || (m_valid && m_done && !trap && m_cls == C_VSET)) ms_vs <= 2'b11;
            if (m_valid && m_done && !trap && m_cls == C_VSET) begin
                vl <= vs_new[6:0]; vill <= vs_bad;
                vsew <= vs_bad ? 2'd0 : vs_type[4:3]; vta <= !vs_bad && vs_type[6]; vma <= !vs_bad && vs_type[7];
            end
        end
    end

    // ------------------------------------------------------------------ WB
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_valid <= 1'b0; w_wr <= 1'b0; w_rd <= 5'd0; w_data <= 64'd0; w_pc <= 64'd0; w_inst <= NOP;
        end else begin
            w_valid <= m_valid && m_done && !trap;
            w_wr    <= m_wr;
            w_rd    <= m_rd;
            w_data  <= m_late ? late_val : m_res;
            w_pc    <= m_pc;
            w_inst  <= m_inst;
        end
    end
    assign commit_valid = w_valid;
    assign commit_pc    = w_pc;
    assign commit_inst  = w_inst;
    assign commit_we    = w_wr && (w_rd != 5'd0);
    assign commit_rd    = w_rd;
    assign commit_data  = w_data;

    // ------------------------------------------------------------------ bus master
    typedef enum logic [2:0] { O_NONE, O_DATA, O_FETCH, O_STORE, O_WALK } owner_t;
    owner_t owner;
    logic i_req;
    assign i_req   = iu_hit && !if_hit;
    assign w_ack   = (owner == O_WALK) && bus_ack;
    assign w_pte   = bus_rdata[{w_addr[4:3], 6'd0} +: 64];
    assign d_pend  = (owner == O_DATA);
    assign d_ack   = d_pend && bus_ack;
    assign sb_busy = (owner == O_STORE);
    assign sb_pop  = sb_busy && bus_ack;

    logic [255:0] amo_lane;
    assign amo_lane = {192'd0, m_b};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            owner <= O_NONE; bus_req <= 1'b0; bus_kind <= K_LINE; bus_addr <= 64'd0; bus_size <= 2'd0;
            bus_amo <= 5'd0; bus_wdata <= 256'd0; bus_wstrb <= 32'd0;
        end else if (owner != O_NONE) begin
            if (bus_ack) begin owner <= O_NONE; bus_req <= 1'b0; end
        end else if (d_req) begin
            owner <= O_DATA; bus_req <= 1'b1; bus_kind <= d_kind; bus_size <= f3[1:0]; bus_amo <= m_inst[31:27];
            case (d_kind)
                K_LINE:  bus_addr <= {pa_now[63:5], 5'd0};
                K_WRITE: bus_addr <= {pa_now[63:5], 5'd0};
                default: bus_addr <= {pa_now[63:3], ea[2:0]};
            endcase
            bus_wdata <= (d_kind == K_WRITE) ? vst_line : (d_kind == K_IOW) ? {192'd0, st_wide[63:0]} : amo_lane;
            bus_wstrb <= (d_kind == K_WRITE) ? vst_strb : {24'd0, st_strb[7:0]};
        end else if (w_req && is_ram(w_addr) && pmp_w && sb_empty && !sb_push) begin
            owner <= O_WALK; bus_req <= 1'b1; bus_kind <= K_LINE; bus_addr <= {w_addr[63:5], 5'd0};
        end else if (i_req && !flush_all && !redirect) begin
            owner <= O_FETCH; bus_req <= 1'b1; bus_kind <= K_LINE; bus_addr <= 64'({iu_page, fpc[11:5], 5'd0});
        end else if (sb_v[0] && !(sb_push && merge_ok && merge_idx == 2'd0)) begin
            owner <= O_STORE; bus_req <= 1'b1; bus_kind <= K_WRITE;
            bus_addr  <= {sb_addr[0][60:2], 5'd0};
            bus_wdata <= {4{sb_data[0]}};
            bus_wstrb <= {24'd0, sb_strb[0]} << {sb_addr[0][1:0], 3'd0};
        end
    end

    // cache fill, own-store update, invalidation: one bus transaction at a time, whoever's it is
    assign own_write = bus_ack && (bus_kind == K_WRITE || bus_kind == K_AMO || bus_kind == K_SC);
    assign ic_fill   = bus_ack && (owner == O_FETCH);
    assign dc_fill   = d_ack && (bus_kind == K_LINE) && (m_cls == C_LOAD);
    assign l1_inval  = (own_write && owner != O_STORE) || snoop_valid;
    assign l1_maddr  = snoop_valid ? snoop_addr[PAW-1:5] : bus_addr[PAW-1:5];
    assign l1_wdata  = dc_fill ? bus_rdata : bus_wdata;
    omnibus_l1 #(.PAW(PAW)) u_icache (
        .clk(clk), .rst_n(rst_n), .raddr({iu_page, fpc[11:5]}), .hit(ic_hit), .line(if_line), .maddr(l1_maddr),
        .fill(ic_fill), .update(1'b0), .invalidate(own_write || snoop_valid), .wdata(bus_rdata), .wstrb(32'd0)
    );
    omnibus_l1 #(.PAW(PAW)) u_dcache (
        .clk(clk), .rst_n(rst_n), .raddr(pa_now[PAW-1:5]), .hit(dc_hit), .line(dc_line), .maddr(l1_maddr),
        .fill(dc_fill), .update(own_write && owner == O_STORE), .invalidate(l1_inval), .wdata(l1_wdata), .wstrb(bus_wstrb)
    );
endmodule
