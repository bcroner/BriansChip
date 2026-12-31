// BriansOmnibus hart: single-issue, in-order, five stages (IF ID EX MEM WB), machine mode.
//   RV64IMAFD + Zicsr + Zifencei, RVV subset, X-Omnibus flag ops and CSRs.
//   * Floating point executes in MEM, one operation at a time; vector floating point sends its
//     elements through the same unit. All but divide and square root take one cycle there, which
//     a real clock could not meet: fpu latency is where this design would need pipelining.
//   * Every architectural side effect happens in MEM, so traps are precise.
//   * Misaligned scalar loads and stores to RAM work in hardware (x86 guests need them).
//   * Stores go through a four-entry store buffer. With CSR 0x7C0 = 0 (RVWMO) a store may
//     merge into any waiting entry, which can make it visible before an older store; with
//     CSR 0x7C0 = 1 it is a strict FIFO, which is x86-TSO.
//   * A store to a page marked "translated code" traps before it is performed:
//     mcause 24 (designated for custom use), mtval = guest address.
module omnibus_rv64_cpu #(
    parameter logic [63:0] HART_ID  = 64'd0,
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0000_0000_8000_0000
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
        C_VSTORE = 5'd13, C_VALU = 5'd14, C_FP = 5'd16, C_VFP = 5'd17;
    localparam logic [2:0] K_LINE = 3'd0, K_WRITE = 3'd1, K_AMO = 3'd2, K_LR = 3'd3,
        K_SC = 3'd4, K_IOR = 3'd5, K_IOW = 3'd6;
    localparam logic [31:0] NOP = 32'h0000_0013;

    function automatic logic is_ram(input logic [63:0] a);
        is_ram = (a >= 64'h8000_0000) && (a < 64'h8000_0000 + RAM_BYTES);
    endfunction

    // ------------------------------------------------------------------ L1 caches
    // 2 KB each, direct mapped, 32-byte lines, D side write-through without write-allocate.
    logic [255:0] ic_data [0:63], dc_data [0:63];
    logic [52:0]  ic_tag  [0:63], dc_tag  [0:63];
    logic [63:0]  ic_v, dc_v;

    // ------------------------------------------------------------------ pipeline registers
    logic [63:0] pc;
    logic        d_valid, d_fault;
    logic [63:0] d_pc;
    logic [31:0] d_inst;

    logic        x_valid, x_exc, x_wr, x_late, x_flagwe;
    logic [63:0] x_pc, x_a, x_b, x_imm, x_cause;
    logic [31:0] x_inst;
    logic [4:0]  x_cls;
    logic [4:0]  x_rs1, x_rs2, x_rd;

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

    // ------------------------------------------------------------------ IF
    logic        if_hit, if_fault;
    logic [31:0] if_inst;
    assign if_hit   = ic_v[pc[10:5]] && (ic_tag[pc[10:5]] == pc[63:11]);
    assign if_fault = !is_ram(pc);
    assign if_inst  = ic_data[pc[10:5]][{pc[4:2], 5'd0} +: 32];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc <= RESET_PC; d_valid <= 1'b0; d_fault <= 1'b0; d_pc <= 64'd0; d_inst <= NOP;
        end else if (flush_all) begin
            pc <= flush_pc; d_valid <= 1'b0;
        end else if (redirect) begin
            pc <= redirect_pc; d_valid <= 1'b0;
        end else if (d_ready) begin
            d_valid <= if_hit || if_fault;
            d_fault <= if_fault;
            d_pc    <= pc;
            d_inst  <= if_fault ? NOP : if_inst;
            if (if_hit) pc <= pc + 64'd4;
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

    logic [63:0] gpr [0:31];
    logic [63:0] rf1, rf2;
    always_comb begin
        rf1 = (dec_rs1 == 5'd0) ? 64'd0 : gpr[dec_rs1];
        rf2 = (dec_rs2 == 5'd0) ? 64'd0 : gpr[dec_rs2];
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
            x_inst <= NOP; x_cls <= 5'd0; x_rs1 <= 5'd0; x_rs2 <= 5'd0; x_rd <= 5'd0;
        end else if (flush_all || redirect) begin
            x_valid <= 1'b0;
        end else if (x_ready) begin
            x_valid  <= d_valid && !hazard;
            x_pc     <= d_pc;
            x_inst   <= d_inst;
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
            x_cause  <= d_fault ? 64'd1 : 64'd2;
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
        .inst(x_inst), .pc(x_pc), .rs1v(fwd_a), .rs2v(fwd_b), .imm(x_imm),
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
            m_inst <= NOP; m_cls <= 5'd0; m_rd <= 5'd0; m_flags <= 5'd0;
        end else if (flush_all) begin
            m_valid <= 1'b0;
        end else if (m_ready) begin
            m_valid  <= x_valid && x_done;
            m_pc     <= x_pc;
            m_inst   <= x_inst;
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
            m_tval   <= (x_cause == 64'd2) ? {32'd0, x_inst} : x_pc;
            if (!x_exc && redirect && redirect_pc[1]) begin       // no compressed instructions
                m_exc <= 1'b1; m_cause <= 64'd0; m_tval <= redirect_pc; m_wr <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------ FP registers
    logic [63:0] fpr [0:31];
    logic        m_fpmem, fpr_we;              // FLW, FLD, FSW, FSD
    logic [63:0] fpr_wdata;
    assign m_fpmem = (m_cls == C_LOAD || m_cls == C_STORE) && (m_inst[2:0] == 3'b111);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) for (int i = 0; i < 32; i = i + 1) fpr[i] <= 64'd0;
        else if (fpr_we) fpr[m_inst[11:7]] <= fpr_wdata;
    end

    // ------------------------------------------------------------------ MEM: address path
    logic [2:0]  f3;
    logic [63:0] ea, va_now, pa_now;
    logic [3:0]  nbytes;
    logic        half, crosses, tlb_hit, watch_hit;
    logic [1:0]  beat;
    logic        is_vmem;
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

    logic [63:0] mmu_pa, smc_gpa_unused;
    logic        smc_raw;
    omnibus_mmu u_mmu (
        .clk(clk), .rst_n(rst_n), .tlb_we(tlb_we), .tlb_slot(tlb_slot),
        .cfg_gva_vpn(cfg_gva_vpn), .cfg_hpa_ppn(cfg_hpa_ppn),
        .cfg_is_jit_code(cfg_is_jit_code), .cfg_valid(cfg_valid),
        .mem_req_valid(1'b1),
        .mem_is_write(m_cls == C_STORE || m_cls == C_VSTORE || (m_cls == C_AMO && m_inst[31:27] != 5'b00010)),
        .guest_vaddr(va_now), .tlb_hit(tlb_hit), .host_paddr(mmu_pa),
        .smc_trap_valid(smc_raw), .smc_trap_gpa(smc_gpa_unused)
    );
    assign pa_now    = tlb_hit ? mmu_pa : va_now;
    assign watch_hit = smc_raw;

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
        st_wide  = {64'd0, m_fpmem ? fpr[m_inst[24:20]] : m_b} << {ea[2:0], 3'd0};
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
    logic         dc_hit, ld_part, ld_ok;
    logic [63:0]  ld_dword, ld_lo;
    logic [7:0]   ld_need, ld_fwd;
    logic [15:0]  need_wide;
    logic [127:0] ld_pair;
    logic [63:0]  ld_shift, ld_val;
    assign dc_hit = dc_v[pa_now[10:5]] && (dc_tag[pa_now[10:5]] == pa_now[63:11]);
    always_comb begin
        ld_dword  = dc_data[pa_now[10:5]][{pa_now[4:3], 6'd0} +: 64];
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
    logic         v_alu_we, v_ld_we;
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
    assign f_rs1       = fpr[m_inst[19:15]];
    assign f_rs2       = fpr[m_inst[24:20]];
    assign f_rs3       = fpr[m_inst[31:27]];
    assign is_opfvf    = (m_inst[6:0] == 7'b1010111) && (f3 == 3'b101);
    assign v_scalar_in = !is_opfvf ? m_a : (vsew == 2'd2 && f_rs1[63:32] != 32'hFFFF_FFFF) ? 64'h7FC0_0000 : f_rs1;

    logic [511:0] vs1_data, vs2_data, vfp_wdata, vfp_wmask;
    logic         vfp_we;
    omnibus_vector_unit u_vec (
        .clk(clk), .rst_n(rst_n), .alu_we(v_alu_we), .inst(m_inst), .rs1v(v_scalar_in), .sew(vsew), .vl(vl),
        .scalar_out(v_scalar), .ld_we(v_ld_we), .ld_strb(v_strb), .ld_data(v_ldata), .st_data(v_sdata),
        .vs1_data(vs1_data), .vs2_data(vs2_data), .fp_we(vfp_we), .fp_wdata(vfp_wdata), .fp_wmask(vfp_wmask),
        .guest_isa(guest_isa), .guest_vreg_idx(guest_vreg_idx), .guest_vreg_we(guest_vreg_we),
        .guest_vreg_wdata(guest_vreg_wdata), .guest_vreg_rdata(guest_vreg_rdata)
    );

    // ------------------------------------------------------------------ floating point
    logic [2:0]  frm;
    logic [4:0]  fflags, fpu_flags;
    logic        fpu_start, fpu_done, fp_uses_rm, fp_rm_bad;
    logic [2:0]  fp_rm;
    logic [31:0] fpu_op;
    logic [63:0] fpu_a, fpu_b, fpu_c, fpu_x, fpu_res;
    logic [3:0]  ve;                                     // vector element being computed
    logic [63:0] e_s2, e_s1, e_d;
    logic        v_dbl, v_cmp, v_cmp_not, ve_last;
    logic [5:0]  vf6;
    assign vf6     = m_inst[31:26];
    assign v_dbl   = (vsew == 2'd3);
    assign ve_last = ({3'd0, ve} + 7'd1 == vl);
    assign v_cmp   = (vf6[5:3] == 3'b011);
    assign v_cmp_not = (vf6 == 6'b011100);               // vmfne = not vmfeq

    always_comb begin
        if (v_dbl) begin
            e_s2 = vs2_data[{ve[2:0], 6'd0} +: 64];
            e_s1 = vs1_data[{ve[2:0], 6'd0} +: 64];
            e_d  = v_sdata[{ve[2:0], 6'd0} +: 64];
        end else begin
            e_s2 = {32'hFFFF_FFFF, vs2_data[{ve, 5'd0} +: 32]};
            e_s1 = {32'hFFFF_FFFF, vs1_data[{ve, 5'd0} +: 32]};
            e_d  = {32'hFFFF_FFFF, v_sdata[{ve, 5'd0} +: 32]};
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
    omnibus_fpu u_fpu (
        .clk(clk), .rst_n(rst_n), .flush_i(trap), .start_i(fpu_start), .op_i(fpu_op), .rm_i(fp_rm),
        .a_i(fpu_a), .b_i(fpu_b), .c_i(fpu_c), .x_i(fpu_x), .done_o(fpu_done), .result_o(fpu_res), .flags_o(fpu_flags)
    );

    // Elements collect here, so a destination that overlaps a source is safe.
    logic [511:0] vfp_buf;
    always_comb begin
        vfp_wdata = vfp_buf;
        vfp_wmask = '0;
        if (v_cmp)      vfp_wdata[{5'd0, ve}] = fpu_res[0] ^ v_cmp_not;
        else if (v_dbl) vfp_wdata[{ve[2:0], 6'd0} +: 64] = fpu_res;
        else            vfp_wdata[{ve, 5'd0} +: 32] = fpu_res[31:0];
        for (int k = 0; k < 16; k = k + 1)
            if (k < vl) begin
                if (v_cmp)      vfp_wmask[k] = 1'b1;
                else if (v_dbl) begin if (k < 8) vfp_wmask[(k % 8) * 64 +: 64] = '1; end
                else            vfp_wmask[k * 32 +: 32] = '1;
            end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin ve <= 4'd0; vfp_buf <= '0; end
        else if (trap || m_ready) ve <= 4'd0;
        else if (m_cls == C_VFP && fpu_done) begin ve <= ve + 4'd1; vfp_buf <= vfp_wdata; end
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
    logic        mie_g, mpie;
    logic [1:0]  ms_vs, ms_fs;
    logic [63:0] mie, mip, mtvec, mscratch, mepc, mcause, mtval, mcycle, minstret;
    logic [63:0] csr_rd, csr_wd, csr_src, ext_rd;
    logic [11:0] csr_a;
    logic        csr_ok, csr_we, is_csr;
    assign csr_a  = m_inst[31:20];
    assign is_csr = (m_cls == C_SYS) && (f3 != 3'b000);
    assign mip    = {52'd0, irq_external, 3'd0, irq_timer, 3'd0, irq_software, 3'd0};
    always_comb begin
        csr_ok = 1'b1;
        case (csr_a)
            12'h300: csr_rd = {ms_fs == 2'b11 || ms_vs == 2'b11, 48'd0, ms_fs, 2'b11, ms_vs, 1'b0, mpie, 3'd0, mie_g, 3'd0};
            12'h301: csr_rd = 64'h8000_0000_0080_1129;            // RV64 A D F I M X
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
            12'h7C0, 12'h7C1: csr_rd = ext_rd;
            12'h001: begin csr_rd = {59'd0, fflags}; csr_ok = (ms_fs != 2'b00); end
            12'h002: begin csr_rd = {61'd0, frm}; csr_ok = (ms_fs != 2'b00); end
            12'h003: begin csr_rd = {56'd0, frm, fflags}; csr_ok = (ms_fs != 2'b00); end
            12'h008: csr_rd = 64'd0;                              // vstart is always 0
            12'hC20: csr_rd = {57'd0, vl};
            12'hC21: csr_rd = {vill, 55'd0, vma, vta, 1'b0, vsew, 3'd0};
            12'hC22: csr_rd = 64'd64;
            default: begin csr_rd = 64'd0; csr_ok = 1'b0; end
        endcase
        if ((csr_a == 12'h008 || csr_a[11:2] == 10'h308) && ms_vs == 2'b00) csr_ok = 1'b0;   // vstart, vl, vtype, vlenb
        csr_src = f3[2] ? {59'd0, m_inst[19:15]} : m_a;
        case (f3[1:0])
            2'b01:   csr_wd = csr_src;
            2'b10:   csr_wd = csr_rd | csr_src;
            default: csr_wd = csr_rd & ~csr_src;
        endcase
    end
    logic csr_writes;
    assign csr_writes = is_csr && (f3[1:0] == 2'b01 || m_inst[19:15] != 5'd0);

    omnibus_isa_ext u_ext (
        .clk(clk), .rst_n(rst_n), .csr_we(csr_we), .flag_update_en(m_valid && m_done && m_flagwe),
        .csr_addr(csr_a), .csr_wdata(csr_wd), .csr_rdata(ext_rd), .alu_flags(m_flags),
        .shadow_flags(arch_flags), .tso_mode_active(tso_memory_en)
    );
    assign shadow_flags_out = arch_flags;

    // ------------------------------------------------------------------ MEM: control
    logic        started;                      // this instruction has already touched the bus or moved on
    logic        d_req, d_pend, d_ack;         // data-side request to the bus arbiter below
    logic [2:0]  d_kind;
    logic        irq_any, take_irq, trap, exc_now, is_mret;
    logic [63:0] irq_pend, trap_cause, trap_tval, late_val;
    assign irq_pend = mie & mip;
    assign irq_any  = (irq_pend != 64'd0);
    // WFI finishes first, so mepc is the instruction after it.
    assign take_irq = m_valid && mie_g && irq_any && !started && !d_pend && (m_inst != 32'h1050_0073);
    assign is_mret  = (m_inst == 32'h3020_0073);

    always_comb begin
        exc_now = m_exc; trap_cause = m_cause; trap_tval = m_tval;
        if (!m_exc) begin
            case (m_cls)
                C_LOAD, C_STORE: begin
                    if (m_fpmem && ms_fs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst}; end
                    else if (watch_hit) begin exc_now = 1'b1; trap_cause = 64'd24; trap_tval = half ? va_now : ea; end
                    else if (!is_ram(pa_now)) begin
                        trap_tval = ea;
                        // bit 47 alone set: another die (uncached, like a device)
                        if (pa_now[63:31] != 33'd0 && pa_now[63:47] != 17'd1) begin exc_now = 1'b1; trap_cause = (m_cls == C_STORE) ? 64'd7 : 64'd5; end
                        else if ((ea[2:0] & 3'(nbytes - 4'd1)) != 3'd0) begin
                            exc_now = 1'b1; trap_cause = (m_cls == C_STORE) ? 64'd6 : 64'd4;
                        end
                    end
                end
                C_AMO: begin
                    trap_tval = ea;
                    if ((ea[2:0] & 3'(nbytes - 4'd1)) != 3'd0) begin
                        exc_now = 1'b1; trap_cause = (m_inst[31:27] == 5'b00010) ? 64'd4 : 64'd6;
                    end else if (watch_hit) begin exc_now = 1'b1; trap_cause = 64'd24; end
                    else if (!is_ram(pa_now)) begin
                        exc_now = 1'b1; trap_cause = (m_inst[31:27] == 5'b00010) ? 64'd5 : 64'd7;
                    end
                end
                C_VLOAD, C_VSTORE: begin
                    if (vill || vbytes_full > 10'd64 || ms_vs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst}; end
                    else if (vl != 7'd0 && watch_hit) begin exc_now = 1'b1; trap_cause = 64'd24; trap_tval = (beat == 2'd0) ? ea : va_now; end
                    else if (vl != 7'd0 && !is_ram(pa_now)) begin
                        exc_now = 1'b1; trap_cause = (m_cls == C_VSTORE) ? 64'd7 : 64'd5; trap_tval = ea;
                    end
                end
                C_VSET: if (ms_vs == 2'b00) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst}; end
                C_FP: if (ms_fs == 2'b00 || fp_rm_bad) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst}; end
                C_VFP: if (vill || !vsew[1] || ms_vs == 2'b00 || ms_fs == 2'b00 || fp_rm_bad) begin
                    exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst};
                end
                C_VALU: if (vill || ms_vs == 2'b00 || (f3[1:0] == 2'b01 && (ms_fs == 2'b00 || !vsew[1]))) begin exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst}; end
                C_SYS: begin
                    if (is_csr) begin
                        if (!csr_ok || (csr_writes && csr_a[11:10] == 2'b11)) begin
                            exc_now = 1'b1; trap_cause = 64'd2; trap_tval = {32'd0, m_inst};
                        end
                    end else if (m_inst[31:20] == 12'h000) begin exc_now = 1'b1; trap_cause = 64'd11; trap_tval = 64'd0; end
                    else if (m_inst[31:20] == 12'h001) begin exc_now = 1'b1; trap_cause = 64'd3; trap_tval = m_pc; end
                end
                default: ;
            endcase
        end
        if (take_irq) begin
            trap_tval  = 64'd0;
            trap_cause = 64'h8000_0000_0000_0007;
            if (irq_pend[3])  trap_cause = 64'h8000_0000_0000_0003;
            if (irq_pend[11]) trap_cause = 64'h8000_0000_0000_000B;
        end
    end
    // FP operations whose result goes to an integer register
    logic m_wr_op;
    assign m_wr_op = (m_inst[6:0] == 7'b1010011) && (m_inst[31:27] == 5'b10100 || m_inst[31:27] == 5'b11000 || m_inst[31:27] == 5'b11100);
    assign trap = m_valid && !d_pend && (take_irq || exc_now);

    always_comb begin
        m_done = 1'b1; d_req = 1'b0; d_kind = K_LINE; sb_push = 1'b0;
        v_alu_we = 1'b0; v_ld_we = 1'b0; late_val = m_res;
        fpu_start = 1'b0; vfp_we = 1'b0; fpr_we = 1'b0; fpr_wdata = fpu_res;
        if (m_valid && !trap) begin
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
                    fpu_start = 1'b1;
                    m_done    = fpu_done;
                    late_val  = fpu_res;
                    fpr_we    = fpu_done && !m_wr_op;
                end
                C_VFP: if (vl != 7'd0) begin
                    fpu_start = 1'b1;
                    m_done    = fpu_done && ve_last;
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
                    v_alu_we = !(!f3[2] && f3[1:0] != 2'b00 && f3[1:0] != 2'b11 && m_inst[31:26] == 6'b010000);
                    fpr_we    = (f3 == 3'b001);                                            // vfmv.f.s
                    fpr_wdata = (vsew == 2'd3) ? v_scalar : {32'hFFFF_FFFF, v_scalar[31:0]};
                end
                C_SYS: begin
                    late_val = csr_rd;
                    if (is_csr && csr_a == 12'h7C0) m_done = sb_empty;     // switch ordering on an empty buffer
                    if (m_inst == 32'h1050_0073) m_done = irq_any;         // wfi
                end
                default: ;
            endcase
        end
    end
    assign csr_we  = m_valid && !trap && m_done && csr_writes;
    assign m_ready = !m_valid || (m_done && !trap);

    always_comb begin
        flush_all = 1'b0; flush_pc = {mtvec[63:2], 2'b00};
        if (trap) begin
            flush_all = 1'b1;
            if (take_irq && mtvec[0]) flush_pc = {mtvec[63:2], 2'b00} + {58'd0, trap_cause[3:0], 2'b00};
        end else if (m_valid && m_done && m_cls == C_SYS && is_mret) begin
            flush_all = 1'b1; flush_pc = mepc;
        end else if (m_valid && m_done && m_cls == C_FENCEI) begin
            flush_all = 1'b1; flush_pc = m_pc + 64'd4;
        end
    end
    // Retiring MRET / FENCE.I flushes younger work but must itself leave MEM.
    assign smc_trap_valid = trap && !take_irq && (trap_cause == 64'd24);
    assign smc_trap_gpa   = trap_tval;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            half <= 1'b0; beat <= 2'd0; started <= 1'b0; ld_lo <= 64'd0;
        end else if (trap || m_ready) begin
            half <= 1'b0; beat <= 2'd0; started <= 1'b0;
        end else begin
            if (m_cls == C_LOAD && is_ram(pa_now) && ld_ok && crosses && !half) begin
                half <= 1'b1; ld_lo <= ld_dword; started <= 1'b1;
            end
            if (m_cls == C_STORE && sb_push && crosses && !half) begin half <= 1'b1; started <= 1'b1; end
            if (m_cls == C_FP || m_cls == C_VFP) started <= 1'b1;
            if (is_vmem && d_ack) begin beat <= beat + 2'd1; started <= 1'b1; end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mie_g <= 1'b0; mpie <= 1'b0; ms_vs <= 2'b00; ms_fs <= 2'b00; frm <= 3'd0; fflags <= 5'd0; mie <= 64'd0; mtvec <= 64'd0; mscratch <= 64'd0;
            mepc <= 64'd0; mcause <= 64'd0; mtval <= 64'd0; mcycle <= 64'd0; minstret <= 64'd0;
            vl <= 7'd0; vsew <= 2'd0; vill <= 1'b1; vta <= 1'b0; vma <= 1'b0;
        end else begin
            mcycle <= mcycle + 64'd1;
            if (m_valid && m_done && !trap) minstret <= minstret + 64'd1;
            if (trap) begin
                mepc <= m_pc; mcause <= trap_cause; mtval <= trap_tval; mpie <= mie_g; mie_g <= 1'b0;
            end else if (m_valid && m_done && m_cls == C_SYS && is_mret) begin
                mie_g <= mpie; mpie <= 1'b1;
            end else if (csr_we) begin
                case (csr_a)
                    12'h300: begin mie_g <= csr_wd[3]; mpie <= csr_wd[7]; ms_vs <= csr_wd[10:9]; ms_fs <= csr_wd[14:13]; end
                    12'h001: begin fflags <= csr_wd[4:0]; ms_fs <= 2'b11; end
                    12'h002: begin frm <= csr_wd[2:0]; ms_fs <= 2'b11; end
                    12'h003: begin {frm, fflags} <= csr_wd[7:0]; ms_fs <= 2'b11; end
                    12'h304: mie      <= csr_wd & 64'h888;
                    12'h305: mtvec    <= {csr_wd[63:2], 1'b0, csr_wd[0]};
                    12'h340: mscratch <= csr_wd;
                    12'h341: mepc     <= {csr_wd[63:2], 2'b00};
                    12'h342: mcause   <= csr_wd;
                    12'h343: mtval    <= csr_wd;
                    12'hB00: mcycle   <= csr_wd;
                    12'hB02: minstret <= csr_wd;
                    default: ;
                endcase
            end
            if (fpu_start && fpu_done) begin fflags <= fflags | fpu_flags; ms_fs <= 2'b11; end
            if (fpr_we) ms_fs <= 2'b11;
            if (vfp_we || v_alu_we || v_ld_we || (m_valid && m_done && !trap && m_cls == C_VSET)) ms_vs <= 2'b11;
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
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) for (int i = 0; i < 32; i = i + 1) gpr[i] <= 64'd0;
        else if (w_valid && w_wr && w_rd != 5'd0) gpr[w_rd] <= w_data;
    end
    assign commit_valid = w_valid;
    assign commit_pc    = w_pc;
    assign commit_inst  = w_inst;
    assign commit_we    = w_wr && (w_rd != 5'd0);
    assign commit_rd    = w_rd;
    assign commit_data  = w_data;

    // ------------------------------------------------------------------ bus master
    typedef enum logic [1:0] { O_NONE, O_DATA, O_FETCH, O_STORE } owner_t;
    owner_t owner;
    logic i_req;
    assign i_req   = !if_hit && !if_fault;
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
        end else if (i_req && !flush_all && !redirect) begin
            owner <= O_FETCH; bus_req <= 1'b1; bus_kind <= K_LINE; bus_addr <= {pc[63:5], 5'd0};
        end else if (sb_v[0] && !(sb_push && merge_ok && merge_idx == 2'd0)) begin
            owner <= O_STORE; bus_req <= 1'b1; bus_kind <= K_WRITE;
            bus_addr  <= {sb_addr[0][60:2], 5'd0};
            bus_wdata <= {4{sb_data[0]}};
            bus_wstrb <= {24'd0, sb_strb[0]} << {sb_addr[0][1:0], 3'd0};
        end
    end

    // cache fill, own-store update, invalidation
    logic own_write;
    assign own_write = bus_ack && (bus_kind == K_WRITE || bus_kind == K_AMO || bus_kind == K_SC);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ic_v <= 64'd0; dc_v <= 64'd0;
        end else begin
            if (bus_ack && owner == O_FETCH) begin
                ic_v[bus_addr[10:5]] <= 1'b1; ic_tag[bus_addr[10:5]] <= bus_addr[63:11]; ic_data[bus_addr[10:5]] <= bus_rdata;
            end
            if (d_ack && bus_kind == K_LINE && m_cls == C_LOAD) begin
                dc_v[bus_addr[10:5]] <= 1'b1; dc_tag[bus_addr[10:5]] <= bus_addr[63:11]; dc_data[bus_addr[10:5]] <= bus_rdata;
            end
            if (own_write) begin
                if (ic_tag[bus_addr[10:5]] == bus_addr[63:11]) ic_v[bus_addr[10:5]] <= 1'b0;
                if (dc_tag[bus_addr[10:5]] == bus_addr[63:11]) begin
                    if (owner == O_STORE) begin
                        for (int b = 0; b < 32; b = b + 1)
                            if (bus_wstrb[b]) dc_data[bus_addr[10:5]][b*8 +: 8] <= bus_wdata[b*8 +: 8];
                    end else dc_v[bus_addr[10:5]] <= 1'b0;
                end
            end
            if (snoop_valid) begin
                if (ic_tag[snoop_addr[10:5]] == snoop_addr[63:11]) ic_v[snoop_addr[10:5]] <= 1'b0;
                if (dc_tag[snoop_addr[10:5]] == snoop_addr[63:11]) dc_v[snoop_addr[10:5]] <= 1'b0;
            end
        end
    end
endmodule
