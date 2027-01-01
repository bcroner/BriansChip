// Four BriansOmnibus harts on one shared bus.
//   * One transaction at a time, round robin. That makes the bus the global memory order.
//   * L1 caches are write-through; every write invalidates the line in the other three harts
//     (instruction and data side), so there are no dirty or owned states to track.
//   * AMOs, LR and SC are done here as single indivisible transactions.
module omnibus_quad_cluster #(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0000_0000_8000_0000,
    parameter logic [63:0] HART_BASE = 64'd0,
    parameter int PAW = 32,
    parameter int          HARTS    = 4              // 1 to 4; fewer only makes simulation faster
)(
    input  logic         clk,
    input  logic         rst_n,

    // RAM, 32 bytes wide
    output logic         mem_req,
    output logic         mem_we,
    output logic [63:0]  mem_addr,
    output logic [255:0] mem_wdata,
    output logic [31:0]  mem_wstrb,
    input  logic         mem_ack,
    input  logic [255:0] mem_rdata,

    // another die wrote this line of RAM; only pulsed while no RAM access is open here
    input  logic         ext_inval,
    input  logic [63:0]  ext_inval_addr,

    // I/O below 0x8000_0000 and other dies, one dword at a time
    output logic         io_req,
    output logic         io_we,
    output logic [63:0]  io_addr,
    output logic [63:0]  io_wdata,
    output logic [7:0]   io_wstrb,
    input  logic         io_ack,
    input  logic [63:0]  io_rdata,

    // page-watch TLB programming, broadcast to all harts
    input  logic         tlb_we,
    input  logic [3:0]   tlb_slot,
    input  logic [51:0]  cfg_gva_vpn,
    input  logic [51:0]  cfg_hpa_ppn,
    input  logic         cfg_is_jit_code,
    input  logic         cfg_valid,

    input  logic [3:0]   irq_software,
    input  logic [3:0]   irq_timer,
    input  logic [3:0]   irq_external,
    input  logic [3:0]   irq_s_external,
    input  logic [63:0]  mtime,

    output logic [3:0]   core_tso_en,
    output logic [3:0]   core_smc_trap,
    output logic [255:0] core_smc_gpa,
    output logic [3:0]   snoop_invalidate_mask,

    output logic [3:0]   commit_valid,
    output logic [255:0] commit_pc,
    output logic [127:0] commit_inst,
    output logic [3:0]   commit_we,
    output logic [19:0]  commit_rd,
    output logic [255:0] commit_data
);
    localparam logic [2:0] K_LINE = 3'd0, K_WRITE = 3'd1, K_AMO = 3'd2, K_LR = 3'd3,
        K_SC = 3'd4, K_IOR = 3'd5, K_IOW = 3'd6;

    logic [3:0]    b_req, b_ack;
    logic [11:0]   b_kind;
    logic [255:0]  b_addr;
    logic [7:0]    b_size;
    logic [19:0]   b_amo;
    logic [1023:0] b_wdata;
    logic [127:0]  b_wstrb;
    logic [255:0]  rdata;
    logic          snoop_v;
    logic [63:0]   snoop_a;
    logic [1:0]    sel;

    assign snoop_invalidate_mask = ext_inval ? 4'b1111 : snoop_v ? ~(4'b0001 << sel) : 4'b0000;

    genvar c;
    generate
        for (c = 0; c < HARTS; c = c + 1) begin : gen_cores
            logic [255:0] unused_vec;
            logic [4:0]   unused_flags;
            omnibus_rv64_cpu #(.HART_ID(HART_BASE + 64'(c)), .RESET_PC(RESET_PC), .RAM_BYTES(RAM_BYTES), .PAW(PAW)) u_core (
                .clk(clk), .rst_n(rst_n),
                .bus_req(b_req[c]), .bus_kind(b_kind[c*3 +: 3]), .bus_addr(b_addr[c*64 +: 64]),
                .bus_size(b_size[c*2 +: 2]), .bus_amo(b_amo[c*5 +: 5]),
                .bus_wdata(b_wdata[c*256 +: 256]), .bus_wstrb(b_wstrb[c*32 +: 32]),
                .bus_ack(b_ack[c]), .bus_rdata(rdata),
                .snoop_valid(snoop_invalidate_mask[c]), .snoop_addr(snoop_a),
                .tlb_we(tlb_we), .tlb_slot(tlb_slot), .cfg_gva_vpn(cfg_gva_vpn), .cfg_hpa_ppn(cfg_hpa_ppn),
                .cfg_is_jit_code(cfg_is_jit_code), .cfg_valid(cfg_valid),
                .irq_software(irq_software[c]), .irq_timer(irq_timer[c]), .irq_external(irq_external[c]),
                .irq_s_external(irq_s_external[c]),
                .mtime(mtime),
                .guest_isa(2'b00), .guest_vreg_idx(5'd0), .guest_vreg_we(1'b0),
                .guest_vreg_wdata(256'd0), .guest_vreg_rdata(unused_vec),
                .smc_trap_valid(core_smc_trap[c]), .smc_trap_gpa(core_smc_gpa[c*64 +: 64]),
                .tso_memory_en(core_tso_en[c]), .shadow_flags_out(unused_flags),
                .commit_valid(commit_valid[c]), .commit_pc(commit_pc[c*64 +: 64]),
                .commit_inst(commit_inst[c*32 +: 32]), .commit_we(commit_we[c]),
                .commit_rd(commit_rd[c*5 +: 5]), .commit_data(commit_data[c*64 +: 64])
            );
        end
        for (c = HARTS; c < 4; c = c + 1) begin : gen_absent
            assign b_req[c] = 1'b0;
            assign b_kind[c*3 +: 3] = 3'd0;        assign b_addr[c*64 +: 64] = 64'd0;
            assign b_size[c*2 +: 2] = 2'd0;        assign b_amo[c*5 +: 5] = 5'd0;
            assign b_wdata[c*256 +: 256] = 256'd0; assign b_wstrb[c*32 +: 32] = 32'd0;
            assign core_smc_trap[c] = 1'b0;        assign core_smc_gpa[c*64 +: 64] = 64'd0;
            assign core_tso_en[c] = 1'b0;          assign commit_valid[c] = 1'b0;
            assign commit_pc[c*64 +: 64] = 64'd0;  assign commit_inst[c*32 +: 32] = 32'd0;
            assign commit_we[c] = 1'b0;            assign commit_rd[c*5 +: 5] = 5'd0;
            assign commit_data[c*64 +: 64] = 64'd0;
        end
    endgenerate

    // ---- arbiter
    typedef enum logic [1:0] { S_IDLE, S_ACCESS, S_WRITEBACK } state_t;
    state_t       state;
    logic [1:0]   rr, pick;
    logic         any;
    always_comb begin
        any = 1'b0; pick = rr;
        for (int k = 0; k < 4; k = k + 1) begin
            if (!any && b_req[2'(rr + 2'(k))]) begin any = 1'b1; pick = 2'(rr + 2'(k)); end
        end
    end

    logic [2:0]   kind;
    logic [63:0]  addr;
    logic [1:0]   size;
    logic [4:0]   amo;
    logic [255:0] wdata;
    logic [31:0]  wstrb;
    always_comb begin
        kind  = b_kind[sel*3 +: 3];
        addr  = b_addr[sel*64 +: 64];
        size  = b_size[sel*2 +: 2];
        amo   = b_amo[sel*5 +: 5];
        wdata = b_wdata[sel*256 +: 256];
        wstrb = b_wstrb[sel*32 +: 32];
    end

    // ---- LR/SC reservations, one line per hart
    logic [3:0]  rsv_v;
    logic [58:0] rsv_a [0:3];
    logic        sc_ok;
    assign sc_ok = rsv_v[sel] && (rsv_a[sel] == addr[63:5]);

    // ---- AMO arithmetic
    logic [63:0] rd_dword, old_val, src_val, new_val;
    logic [63:0] amo_new;
    logic        lts, ltu, is_w;
    assign is_w     = (size == 2'd2);
    assign rd_dword = mem_rdata[{addr[4:3], 6'd0} +: 64];
    always_comb begin
        old_val = rd_dword;
        src_val = wdata[63:0];
        if (is_w) begin
            old_val = addr[2] ? {{32{rd_dword[63]}}, rd_dword[63:32]} : {{32{rd_dword[31]}}, rd_dword[31:0]};
            src_val = {{32{wdata[31]}}, wdata[31:0]};
        end
        lts = $signed(old_val) < $signed(src_val);
        ltu = old_val < src_val;                      // sign-extending both keeps 32-bit unsigned order
        case (amo)
            5'b00000: new_val = old_val + src_val;
            5'b00100: new_val = old_val ^ src_val;
            5'b01000: new_val = old_val | src_val;
            5'b01100: new_val = old_val & src_val;
            5'b10000: new_val = lts ? old_val : src_val;
            5'b10100: new_val = lts ? src_val : old_val;
            5'b11000: new_val = ltu ? old_val : src_val;
            5'b11100: new_val = ltu ? src_val : old_val;
            default:  new_val = src_val;
        endcase
    end

    logic is_io, needs_wb, finish;
    logic [63:0] old_q;
    logic [7:0]  lane_strb;
    assign is_io    = (kind == K_IOR) || (kind == K_IOW);
    assign needs_wb = (kind == K_AMO);
    assign lane_strb = is_w ? (addr[2] ? 8'hF0 : 8'h0F) : 8'hFF;

    always_comb begin
        mem_req = 1'b0; mem_we = 1'b0; mem_wdata = wdata; mem_wstrb = wstrb;
        mem_addr = {addr[63:5], 5'd0};
        io_req = 1'b0; io_we = (kind == K_IOW);
        io_addr = addr; io_wdata = wdata[63:0]; io_wstrb = wstrb[7:0];
        rdata = mem_rdata;
        finish = 1'b0;
        case (state)
            S_ACCESS: begin
                if (is_io) begin
                    io_req = 1'b1; rdata = {192'd0, io_rdata}; finish = io_ack;
                end else if (kind == K_SC) begin
                    mem_req = sc_ok; mem_we = 1'b1;
                    mem_wdata = {4{is_w ? {2{wdata[31:0]}} : wdata[63:0]}};
                    mem_wstrb = {24'd0, lane_strb} << {addr[4:3], 3'd0};
                    rdata = {255'd0, !sc_ok};
                    finish = !sc_ok || mem_ack;
                end else begin
                    mem_req = 1'b1; mem_we = (kind == K_WRITE);
                    if (kind == K_LR) rdata = {192'd0, old_val};
                    finish = mem_ack && !needs_wb;
                end
            end
            S_WRITEBACK: begin
                mem_req = 1'b1; mem_we = 1'b1;
                mem_wdata = {4{is_w ? {2{amo_new[31:0]}} : amo_new}};
                mem_wstrb = {24'd0, lane_strb} << {addr[4:3], 3'd0};
                rdata = {192'd0, old_q};
                finish = mem_ack;
            end
            default: ;
        endcase
        b_ack = finish ? (4'b0001 << sel) : 4'b0000;
        snoop_a = ext_inval ? ext_inval_addr : addr;
        snoop_v = finish && ((kind == K_WRITE) || (kind == K_AMO) || (kind == K_SC && sc_ok));
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE; rr <= 2'd0; sel <= 2'd0; amo_new <= 64'd0; old_q <= 64'd0; rsv_v <= 4'd0;
            for (int i = 0; i < 4; i = i + 1) rsv_a[i] <= 59'd0;
        end else begin
            case (state)
                S_IDLE: if (any) begin sel <= pick; rr <= pick + 2'd1; state <= S_ACCESS; end
                S_ACCESS: begin
                    if (finish) state <= S_IDLE;
                    else if (needs_wb && mem_ack) begin
                        amo_new <= new_val; old_q <= old_val; state <= S_WRITEBACK;
                    end
                end
                default: if (finish) state <= S_IDLE;
            endcase
            if (snoop_v || ext_inval)
                for (int i = 0; i < 4; i = i + 1)
                    if (rsv_a[i] == snoop_a[63:5]) rsv_v[i] <= 1'b0;
            if (finish && kind == K_SC) rsv_v[sel] <= 1'b0;
            if (finish && kind == K_LR) begin rsv_v[sel] <= 1'b1; rsv_a[sel] <= addr[63:5]; end
        end
    end
endmodule
