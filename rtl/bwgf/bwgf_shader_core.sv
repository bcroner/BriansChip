`timescale 1ns/1ps

// One shader core: 128-bit registers holding four Q16.16 lanes, one instruction at a time.
// An instruction takes four clocks or more: fetch, read the registers, execute, write back.
// Instruction set: docs/PROGRAMMING.md. A program that retires 65,535 instructions without
// reaching HALT is stopped with a fault.
module bwgf_shader_core (
    input  logic         clk,
    input  logic         rst_n,

    input  logic         icache_we,
    input  logic [9:0]   icache_waddr,
    input  logic [63:0]  icache_wdata,

    input  logic         wave_start,
    input  logic [9:0]   entry_pc,
    input  logic [127:0] init_v250,
    input  logic [127:0] init_v251,
    input  logic [127:0] init_v252,
    input  logic [15:0]  render_w,      // row stride of the reflection buffer
    input  logic [15:0]  fb_width,      // full target size, for the light position
    input  logic [15:0]  fb_height,
    output logic         wave_done,
    output logic         wave_fault,
    output logic [127:0] out_v254,

    output logic         sram_req,
    output logic         sram_we,
    output logic [17:0]  sram_addr,
    output logic [63:0]  sram_wdata,
    output logic         sram_lock,     // keep the scratchpad for this core until released
    output logic         at_barrier,    // waiting for the other cores
    input  logic         barrier_open,
    input  logic         sram_grant,
    input  logic [63:0]  sram_rdata
);
    // The core keeps its own copy of the target's size: these settings cross the whole GPU to get here.
    logic [15:0] render_w_q, fb_width_q, fb_height_q;
    always_ff @(posedge clk) begin render_w_q <= render_w; fb_width_q <= fb_width; fb_height_q <= fb_height; end

    logic [63:0]  icache [0:1023];
    logic [127:0] vrf    [0:255];

    always_ff @(posedge clk) if (icache_we) icache[icache_waddr] <= icache_wdata;

    typedef enum logic [4:0] {
        IDLE, FETCH, DECODE, DECODE_EXEC, PBR_SQ, PBR_DIV, PBR_WAIT, MEM_WAIT, ATOMIC_RD, ATOMIC_WR, BARRIER, SEQ_START, SEQ_WAIT,
        TEX_RD00, TEX_WT00, TEX_RD10, TEX_WT10, TEX_RD01, TEX_WT01, TEX_RD11, TEX_WT11, TEX_BLEND, REFL_WAIT,
        WRITEBACK, HALTED
    } state_t;

    state_t state;
    logic [9:0] pc; logic [63:0] ir; logic [127:0] alu_res; logic wb_en;
    logic [15:0] retired;
    logic [17:0] tex_base;
    logic [3:0]  tex_shift;
    logic [5:0]  tx0, ty0, tx1, ty1;
    logic [7:0]  fx, fy;
    logic [31:0] c00, c10, c01, c11, refl_tex;
    logic [127:0] ra, rb, rc;               // the instruction's operands: registers src0, src1 and imm[7:0]
    logic signed [31:0] pbr_gx, pbr_gy, pbr_num, pbr_den;
    logic        pbr;

    wire [7:0] op = ir[63:56], dst = ir[55:48], src0 = ir[47:40], src1 = ir[39:32];
    wire [31:0] imm32 = ir[31:0];

    function automatic logic [127:0] vec_add_q16(input logic [127:0] a, input logic [127:0] b);
        vec_add_q16 = {$signed(a[127:96])+$signed(b[127:96]), $signed(a[95:64])+$signed(b[95:64]),
                       $signed(a[63:32])+$signed(b[63:32]),   $signed(a[31:0])+$signed(b[31:0])};
    endfunction

    function automatic logic [127:0] vec_sub_q16(input logic [127:0] a, input logic [127:0] b);
        vec_sub_q16 = {$signed(a[127:96])-$signed(b[127:96]), $signed(a[95:64])-$signed(b[95:64]),
                       $signed(a[63:32])-$signed(b[63:32]),   $signed(a[31:0])-$signed(b[31:0])};
    endfunction

    function automatic logic [127:0] vec_mul_q16(input logic [127:0] a, input logic [127:0] b);
        automatic logic signed [63:0] p0 = $signed(a[31:0])*$signed(b[31:0]), p1 = $signed(a[63:32])*$signed(b[63:32]);
        automatic logic signed [63:0] p2 = $signed(a[95:64])*$signed(b[95:64]), p3 = $signed(a[127:96])*$signed(b[127:96]);
        vec_mul_q16 = {p3[47:16], p2[47:16], p1[47:16], p0[47:16]};
    endfunction

    // One lane at a time through the shared sequential units. seq_op: 0 divide, 1 square root, 2 log2, 3 exp2
    logic [1:0]  seq_op, seq_lane, seq_last;
    logic [31:0] seq_a, seq_b;
    logic [47:0] div_num, div_den;
    logic [23:0] root;
    logic signed [47:0] quot;
    logic signed [31:0] le_y;
    logic        div_done, sqrt_done, le_done;
    wire         seq_go = (state == SEQ_START);
    wire [1:0]   div_mode = imm32[1:0];                 // 0 Q16.16, 1 signed integer, 2 unsigned integer
    assign seq_a = ra[{seq_lane, 5'd0} +: 32];
    assign seq_b = rb[{seq_lane, 5'd0} +: 32];
    always_comb begin
        div_den = (div_mode == 2'd2) ? {16'd0, seq_b} : {{16{seq_b[31]}}, seq_b};
        case (div_mode)
            2'd0:    div_num = {seq_a, 16'd0};
            2'd2:    div_num = {16'd0, seq_a};
            default: div_num = {{16{seq_a[31]}}, seq_a};
        endcase
        if (pbr) begin div_num = 48'($signed(pbr_num)); div_den = 48'($signed(pbr_den)); end
    end
    bwgf_seq_div #(.W(48)) u_div (.clk, .rst_n, .start((seq_go && seq_op == 2'd0) || state == PBR_DIV), .num(div_num), .den(div_den), .done(div_done), .quot(quot));
    bwgf_seq_sqrt #(.N(24)) u_sqrt (.clk, .rst_n, .start(seq_go && seq_op == 2'd1), .x(seq_a[31] ? 48'd0 : {seq_a, 16'd0}), .done(sqrt_done), .root(root));
    bwgf_seq_log2exp2 u_le (.clk, .rst_n, .start(seq_go && seq_op[1]), .is_exp(seq_op[0]), .x(seq_a), .done(le_done), .y(le_y));
    wire         quot_fits = (quot[47:31] == '0) || (&quot[47:31]);
    logic [31:0] seq_y;
    always_comb begin
        case (seq_op)
            2'd0:    seq_y = (div_mode != 2'd0 || quot_fits) ? quot[31:0] : (quot[47] ? 32'h80000000 : 32'h7FFFFFFF);
            2'd1:    seq_y = {8'd0, root};
            default: seq_y = le_y;
        endcase
    end

    function automatic logic [127:0] vec_min(input logic [127:0] a, input logic [127:0] b);
        for (int i = 0; i < 4; i++) vec_min[i*32 +: 32] = ($signed(b[i*32 +: 32]) < $signed(a[i*32 +: 32])) ? b[i*32 +: 32] : a[i*32 +: 32];
    endfunction

    function automatic logic [127:0] vec_max(input logic [127:0] a, input logic [127:0] b);
        for (int i = 0; i < 4; i++) vec_max[i*32 +: 32] = ($signed(a[i*32 +: 32]) < $signed(b[i*32 +: 32])) ? b[i*32 +: 32] : a[i*32 +: 32];
    endfunction

    function automatic logic [127:0] vec_imul(input logic [127:0] a, input logic [127:0] b);
        for (int i = 0; i < 4; i++) vec_imul[i*32 +: 32] = a[i*32 +: 32] * b[i*32 +: 32];
    endfunction

    // Shift counts are b + bias, modulo 32. kind: 0 left, 1 right, 2 right keeping the sign
    function automatic logic [127:0] vec_shift(input logic [127:0] a, input logic [127:0] b, input logic [4:0] bias, input logic [1:0] kind);
        for (int i = 0; i < 4; i++) begin
            automatic logic [4:0] n = b[i*32 +: 5] + bias;
            case (kind)
                2'd0:    vec_shift[i*32 +: 32] = a[i*32 +: 32] << n;
                2'd1:    vec_shift[i*32 +: 32] = a[i*32 +: 32] >> n;
                default: vec_shift[i*32 +: 32] = $signed(a[i*32 +: 32]) >>> n;
            endcase
        end
    endfunction

    // Each selector nibble: 0-3 a lane of a, 4-7 a lane of b, 8-15 zero
    function automatic logic [127:0] vec_shuffle(input logic [127:0] a, input logic [127:0] b, input logic [15:0] sel);
        for (int i = 0; i < 4; i++) begin
            automatic logic [3:0] s = sel[i*4 +: 4];
            vec_shuffle[i*32 +: 32] = s[3] ? 32'd0 : (s[2] ? b[{s[1:0], 5'd0} +: 32] : a[{s[1:0], 5'd0} +: 32]);
        end
    endfunction

    // Q16.16 0..1 to 0..255, rounded and clamped
    function automatic logic [7:0] to_unorm8(input logic [31:0] v);
        automatic logic [31:0] scaled = ({15'd0, v[16:0]} * 32'd255) + 32'h8000;
        if (v[31]) return 8'd0;
        if (v[30:0] >= 31'h10000) return 8'd255;
        return scaled[23:16];
    endfunction

    function automatic logic [31:0] from_unorm8(input logic [7:0] c);   // c / 255, exact at both ends
        return {16'd0, c, c} + {31'd0, c[7]};
    endfunction

    function automatic logic [7:0] bilerp_ch(input logic [7:0] v00, input logic [7:0] v10,
                                             input logic [7:0] v01, input logic [7:0] v11,
                                             input logic [7:0] wx, input logic [7:0] wy);
        automatic logic [15:0] ix = 16'd256 - {8'd0, wx};
        automatic logic [15:0] iy = 16'd256 - {8'd0, wy};
        automatic logic [15:0] top = ({8'd0, v00} * ix) + ({8'd0, v10} * {8'd0, wx});
        automatic logic [15:0] bot = ({8'd0, v01} * ix) + ({8'd0, v11} * {8'd0, wx});
        automatic logic [31:0] fin = ({16'd0, top} * {16'd0, iy}) + ({16'd0, bot} * {16'd0, wy});
        return fin[23:16];
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; pc <= 0; ir <= 0; alu_res <= 0; wb_en <= 0;
            wave_done <= 0; wave_fault <= 0; out_v254 <= 0; retired <= 0;
            sram_req <= 0; sram_we <= 0; sram_addr <= 0; sram_wdata <= 0; sram_lock <= 0; at_barrier <= 0;
            seq_op <= 0; seq_lane <= 0; seq_last <= 0; pbr <= 0; pbr_gx <= 0; pbr_gy <= 0; pbr_num <= 0; pbr_den <= 0;
        end else begin
            wave_done <= 0; wb_en <= 0;
            case (state)
                IDLE: if (wave_start) begin
                    pc <= entry_pc; wave_fault <= 0; retired <= 16'd0;
                    vrf[250] <= init_v250; vrf[251] <= init_v251; vrf[252] <= init_v252; vrf[255] <= 128'd0;
                    state <= FETCH;
                end
                FETCH: if (retired == 16'hFFFF) begin wave_fault <= 1'b1; state <= HALTED; end
                    else begin ir <= icache[pc]; retired <= retired + 16'd1; state <= DECODE; end
                DECODE: begin ra <= vrf[src0]; rb <= vrf[src1]; rc <= vrf[imm32[7:0]]; state <= DECODE_EXEC; end
                DECODE_EXEC: begin
                    pc <= pc + 10'd1;
                    case (op)
                        8'h00: state <= FETCH;
                        8'h01: begin alu_res <= (src1 == 8'd1) ? {4{imm32}} : ra; wb_en <= 1; state <= WRITEBACK; end
                        8'h02: begin alu_res <= vec_add_q16(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h03: begin alu_res <= vec_sub_q16(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h04: begin alu_res <= vec_mul_q16(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h05: begin alu_res <= vec_add_q16(vec_mul_q16(ra, rb), rc); wb_en <= 1; state <= WRITEBACK; end
                        8'h08: begin
                            automatic logic [127:0] m = vec_mul_q16(ra, rb);
                            alu_res <= {96'd0, m[31:0] + m[63:32] + ((imm32[2:0] == 3'd2) ? 32'd0 : m[95:64]) + ((imm32[2:0] == 3'd4) ? m[127:96] : 32'd0)};
                            wb_en <= 1; state <= WRITEBACK;
                        end
                        8'h09: begin alu_res <= vec_shuffle(ra, rb, imm32[15:0]); wb_en <= 1; state <= WRITEBACK; end
                        8'h0A: begin
                            alu_res <= {96'd0, to_unorm8(ra[127:96]), to_unorm8(ra[95:64]), to_unorm8(ra[63:32]), to_unorm8(ra[31:0])};
                            wb_en <= 1; state <= WRITEBACK;
                        end
                        8'h0B: begin
                            alu_res <= {from_unorm8(ra[31:24]), from_unorm8(ra[23:16]), from_unorm8(ra[15:8]), from_unorm8(ra[7:0])};
                            wb_en <= 1; state <= WRITEBACK;
                        end
                        8'h0C: begin alu_res <= vec_min(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h0D: begin alu_res <= vec_max(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h0E, 8'h0F, 8'h17, 8'h18: begin       // divide, square root, log2, exp2: lanes 0 .. imm[5:4]-1, all four if 0
                            seq_op   <= (op == 8'h0E) ? 2'd0 : (op == 8'h0F) ? 2'd1 : (op == 8'h17) ? 2'd2 : 2'd3;
                            seq_lane <= 2'd0; seq_last <= imm32[5:4] - 2'd1; alu_res <= 128'd0; state <= SEQ_START;
                        end
                        8'h10: begin alu_res <= vec_imul(ra, rb); wb_en <= 1; state <= WRITEBACK; end
                        8'h11: begin alu_res <= ra & rb; wb_en <= 1; state <= WRITEBACK; end
                        8'h12: begin alu_res <= ra | rb; wb_en <= 1; state <= WRITEBACK; end
                        8'h13: begin alu_res <= ra ^ rb; wb_en <= 1; state <= WRITEBACK; end
                        8'h14: begin alu_res <= vec_shift(ra, rb, imm32[4:0], 2'd0); wb_en <= 1; state <= WRITEBACK; end
                        8'h15: begin alu_res <= vec_shift(ra, rb, imm32[4:0], 2'd1); wb_en <= 1; state <= WRITEBACK; end
                        8'h16: begin alu_res <= vec_shift(ra, rb, imm32[4:0], 2'd2); wb_en <= 1; state <= WRITEBACK; end
                        8'h24, 8'h25: begin sram_req <= 1; sram_we <= 0; sram_addr <= (op[0] ? 18'h06000 : 18'h04000) + ra[17:0]; state <= MEM_WAIT; end
                        8'h40:        begin sram_req <= 1; sram_we <= 0; sram_addr <= ra[17:0] + imm32[17:0]; state <= MEM_WAIT; end
                        8'h41:        begin sram_req <= 1; sram_we <= 1; sram_addr <= ra[17:0] + imm32[17:0]; sram_wdata <= rb[63:0]; state <= MEM_WAIT; end
                        8'h46: begin sram_req <= 1; sram_we <= 0; sram_lock <= 1; sram_addr <= ra[17:0] + imm32[17:0]; state <= ATOMIC_RD; end
                        8'h54: begin at_barrier <= 1; state <= BARRIER; end
                        8'h45: begin // IR_PBR_GGX: GGX-shaped screen-space highlight, a/(d^2/4 + a), around a light near the target's centre
                            pbr_gx <= int'({16'd0, rb[47:32]}) - int'({17'd0, fb_width_q[15:1]});
                            pbr_gy <= int'({16'd0, rb[63:48]}) - (int'({17'd0, fb_height_q[15:1]}) - int'({21'd0, fb_height_q[15:5]}) - int'({22'd0, fb_height_q[15:6]}));
                            state  <= PBR_SQ;
                        end
                        8'h44: begin // IR_REFL_BLEND: 75% src0 RGBA8 + 25% reflection buffer pixel at imm32 + py*render_w_q + px
                            refl_tex  <= ra[31:0];
                            sram_req  <= 1'b1;
                            sram_we   <= 1'b0;
                            sram_addr <= imm32[17:0] + 18'((32'(rb[31:16]) * 32'(render_w_q)) + 32'(rb[15:0]));
                            state     <= REFL_WAIT;
                        end
                        8'h43: begin // IR_TEX_SAMPLE: Mipmapped 64x64->8x8 RGBA8 bilinear lookup at L1 0xC000 + imm32
                            automatic logic [2:0]  lod   = ra[63:61];
                            automatic logic [31:0] u_q16 = ra[31:0] >> lod;
                            automatic logic [31:0] v_q16 = {8'd0, ra[55:32]} >> lod;
                            automatic logic [5:0]  mask  = 6'h3F >> lod;
                            automatic logic [17:0] mip_off = (lod == 3'd0) ? 18'h0000 :
                                                             (lod == 3'd1) ? 18'h1000 :
                                                             (lod == 3'd2) ? 18'h1400 : 18'h1500;
                            tex_base <= 18'h0C000 + imm32[17:0] + mip_off;
                            tex_shift <= 4'd6 - {1'b0, lod};
                            tx0 <= u_q16[21:16] & mask;
                            ty0 <= v_q16[21:16] & mask;
                            tx1 <= (u_q16[21:16] + 6'd1) & mask;
                            ty1 <= (v_q16[21:16] + 6'd1) & mask;
                            fx  <= u_q16[15:8];
                            fy  <= v_q16[15:8];
                            state <= TEX_RD00;
                        end
                        8'h50: begin alu_res <= ($signed(ra[31:0]) < $signed(rb[31:0])) ? 128'hFFFFFFFF : 128'd0; wb_en <= 1; state <= WRITEBACK; end
                        8'h51: begin alu_res <= (rc[31:0] != 0) ? ra : rb; wb_en <= 1; state <= WRITEBACK; end
                        8'h52: begin pc <= pc + 10'd1 + imm32[9:0]; state <= FETCH; end
                        8'h53: begin if (ra[31:0] != 0) pc <= pc + 10'd1 + imm32[9:0]; state <= FETCH; end
                        8'h56: begin alu_res <= (ra[31:0] == rb[31:0]) ? 128'hFFFFFFFF : 128'd0; wb_en <= 1; state <= WRITEBACK; end
                        8'h57: begin if (ra[31:0] == 0) pc <= pc + 10'd1 + imm32[9:0]; state <= FETCH; end
                        8'h55: begin out_v254 <= vrf[254]; state <= FETCH; end
                        8'h5F: begin out_v254 <= vrf[254]; state <= HALTED; end
                        default: begin wave_fault <= 1; state <= HALTED; end
                    endcase
                end
                PBR_SQ: begin
                    automatic int dist2 = (pbr_gx * pbr_gx) + (pbr_gy * pbr_gy);
                    automatic int alpha = (imm32[7:0] == 8'd0) ? 32 : int'({24'd0, imm32[7:0]});
                    automatic int a2 = (alpha * alpha) >> 4;
                    pbr_num <= a2 * 180; pbr_den <= (dist2 >> 2) + a2 + 8; pbr <= 1'b1; state <= PBR_DIV;
                end
                PBR_DIV: state <= PBR_WAIT;
                PBR_WAIT: if (div_done) begin
                    automatic logic [31:0] base_c = ra[31:0];
                    automatic int ndf = int'(quot[31:0]);
                    automatic int spec_i = (ndf > 190) ? 190 : ((ndf < 0) ? 0 : ndf);
                    automatic int sr = int'({24'd0, base_c[7:0]})   + spec_i;
                    automatic int sg = int'({24'd0, base_c[15:8]})  + ((spec_i * 245) >> 8);
                    automatic int sb = int'({24'd0, base_c[23:16]}) + ((spec_i * 230) >> 8);
                    automatic logic [7:0] cr = (sr > 255) ? 8'd255 : sr[7:0];
                    automatic logic [7:0] cg = (sg > 255) ? 8'd255 : sg[7:0];
                    automatic logic [7:0] cb = (sb > 255) ? 8'd255 : sb[7:0];
                    alu_res <= {96'd0, base_c[31:24], cb, cg, cr};
                    pbr     <= 1'b0;
                    wb_en   <= 1'b1;
                    state   <= WRITEBACK;
                end
                REFL_WAIT: if (sram_grant) begin
                    automatic logic [31:0] rf = sram_rdata[31:0];
                    automatic logic [9:0] br = ({2'd0, refl_tex[7:0]}   * 10'd3 + {2'd0, rf[7:0]})   >> 2;
                    automatic logic [9:0] bg = ({2'd0, refl_tex[15:8]}  * 10'd3 + {2'd0, rf[15:8]})  >> 2;
                    automatic logic [9:0] bb = ({2'd0, refl_tex[23:16]} * 10'd3 + {2'd0, rf[23:16]}) >> 2;
                    sram_req <= 1'b0;
                    alu_res  <= {96'd0, refl_tex[31:24], bb[7:0], bg[7:0], br[7:0]};
                    wb_en    <= 1'b1;
                    state    <= WRITEBACK;
                end
                // The lock keeps the other cores out between the read and the write
                ATOMIC_RD: if (sram_grant) begin
                    alu_res <= {96'd0, sram_rdata[31:0]};
                    sram_we <= 1; sram_wdata <= {sram_rdata[63:32], sram_rdata[31:0] + rb[31:0]};
                    state <= ATOMIC_WR;
                end
                ATOMIC_WR: if (sram_grant) begin sram_req <= 0; sram_we <= 0; sram_lock <= 0; wb_en <= 1; state <= WRITEBACK; end
                BARRIER: if (barrier_open) begin at_barrier <= 0; state <= FETCH; end
                SEQ_START: state <= SEQ_WAIT;
                SEQ_WAIT: if (div_done || sqrt_done || le_done) begin
                    alu_res[{seq_lane, 5'd0} +: 32] <= seq_y;
                    if (seq_lane == seq_last) begin wb_en <= 1; state <= WRITEBACK; end
                    else begin seq_lane <= seq_lane + 2'd1; state <= SEQ_START; end
                end
                MEM_WAIT: if (sram_grant) begin
                    sram_req <= 0;
                    if (sram_we) begin sram_we <= 0; state <= FETCH; end
                    else begin alu_res <= {64'd0, sram_rdata}; wb_en <= 1; state <= WRITEBACK; end
                end
                TEX_RD00: begin sram_req <= 1; sram_we <= 0; sram_addr <= tex_base + (({12'd0, ty0} << tex_shift) + {12'd0, tx0}); state <= TEX_WT00; end
                TEX_WT00: if (sram_grant) begin sram_req <= 0; c00 <= sram_rdata[31:0]; state <= TEX_RD10; end
                TEX_RD10: begin sram_req <= 1; sram_we <= 0; sram_addr <= tex_base + (({12'd0, ty0} << tex_shift) + {12'd0, tx1}); state <= TEX_WT10; end
                TEX_WT10: if (sram_grant) begin sram_req <= 0; c10 <= sram_rdata[31:0]; state <= TEX_RD01; end
                TEX_RD01: begin sram_req <= 1; sram_we <= 0; sram_addr <= tex_base + (({12'd0, ty1} << tex_shift) + {12'd0, tx0}); state <= TEX_WT01; end
                TEX_WT01: if (sram_grant) begin sram_req <= 0; c01 <= sram_rdata[31:0]; state <= TEX_RD11; end
                TEX_RD11: begin sram_req <= 1; sram_we <= 0; sram_addr <= tex_base + (({12'd0, ty1} << tex_shift) + {12'd0, tx1}); state <= TEX_WT11; end
                TEX_WT11: if (sram_grant) begin sram_req <= 0; c11 <= sram_rdata[31:0]; state <= TEX_BLEND; end
                TEX_BLEND: begin
                    automatic logic [7:0] r = bilerp_ch(c00[7:0],   c10[7:0],   c01[7:0],   c11[7:0],   fx, fy);
                    automatic logic [7:0] g = bilerp_ch(c00[15:8],  c10[15:8],  c01[15:8],  c11[15:8],  fx, fy);
                    automatic logic [7:0] b = bilerp_ch(c00[23:16], c10[23:16], c01[23:16], c11[23:16], fx, fy);
                    automatic logic [7:0] a = bilerp_ch(c00[31:24], c10[31:24], c01[31:24], c11[31:24], fx, fy);
                    alu_res <= {96'd0, a, b, g, r};
                    wb_en <= 1; state <= WRITEBACK;
                end
                WRITEBACK: begin if (wb_en && dst != 8'd255) vrf[dst] <= alu_res; state <= FETCH; end
                HALTED:    begin wave_done <= 1; state <= IDLE; end
                default:   state <= IDLE;
            endcase
        end
    end
endmodule
