`timescale 1ns/1ps

// One shader core: 128-bit registers holding four Q16.16 lanes, one instruction at a time.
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
    input  logic         sram_grant,
    input  logic [63:0]  sram_rdata
);

    logic [63:0]  icache [0:1023];
    logic [127:0] vrf    [0:255];

    always_ff @(posedge clk) if (icache_we) icache[icache_waddr] <= icache_wdata;

    typedef enum logic [3:0] {
        IDLE, FETCH, DECODE_EXEC, MEM_WAIT,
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
            sram_req <= 0; sram_we <= 0; sram_addr <= 0; sram_wdata <= 0;
        end else begin
            wave_done <= 0; wb_en <= 0;
            case (state)
                IDLE: if (wave_start) begin
                    pc <= entry_pc; wave_fault <= 0; retired <= 16'd0;
                    vrf[250] <= init_v250; vrf[251] <= init_v251; vrf[252] <= init_v252; vrf[255] <= 128'd0;
                    state <= FETCH;
                end
                FETCH: if (retired == 16'hFFFF) begin wave_fault <= 1'b1; state <= HALTED; end
                    else begin ir <= icache[pc]; retired <= retired + 16'd1; state <= DECODE_EXEC; end
                DECODE_EXEC: begin
                    pc <= pc + 10'd1;
                    case (op)
                        8'h00: state <= FETCH;
                        8'h01: begin alu_res <= (src1 == 8'd1) ? {4{imm32}} : vrf[src0]; wb_en <= 1; state <= WRITEBACK; end
                        8'h02: begin alu_res <= vec_add_q16(vrf[src0], vrf[src1]); wb_en <= 1; state <= WRITEBACK; end
                        8'h03: begin alu_res <= vec_sub_q16(vrf[src0], vrf[src1]); wb_en <= 1; state <= WRITEBACK; end
                        8'h04: begin alu_res <= vec_mul_q16(vrf[src0], vrf[src1]); wb_en <= 1; state <= WRITEBACK; end
                        8'h05: begin alu_res <= vec_add_q16(vec_mul_q16(vrf[src0], vrf[src1]), vrf[imm32[7:0]]); wb_en <= 1; state <= WRITEBACK; end
                        8'h08: begin
                            automatic logic [127:0] m = vec_mul_q16(vrf[src0], vrf[src1]);
                            alu_res <= {96'd0, $signed(m[31:0]) + $signed(m[63:32]) + $signed(m[95:64])};
                            wb_en <= 1; state <= WRITEBACK;
                        end
                        8'h24, 8'h25: begin sram_req <= 1; sram_we <= 0; sram_addr <= (op[0] ? 18'h06000 : 18'h04000) + vrf[src0][17:0]; state <= MEM_WAIT; end
                        8'h40:        begin sram_req <= 1; sram_we <= 0; sram_addr <= vrf[src0][17:0] + imm32[17:0]; state <= MEM_WAIT; end
                        8'h41:        begin sram_req <= 1; sram_we <= 1; sram_addr <= vrf[src0][17:0] + imm32[17:0]; sram_wdata <= vrf[src1][63:0]; state <= MEM_WAIT; end
                        8'h45: begin // IR_PBR_GGX: GGX-shaped screen-space highlight, a/(d^2/4 + a), around a light near the target's centre
                            automatic logic [31:0] base_c = vrf[src0][31:0];
                            automatic int gx = int'({16'd0, vrf[src1][47:32]}) - int'({17'd0, fb_width[15:1]});
                            automatic int gy = int'({16'd0, vrf[src1][63:48]}) - (int'({17'd0, fb_height[15:1]}) - int'({21'd0, fb_height[15:5]}) - int'({22'd0, fb_height[15:6]}));
                            automatic int dist2 = (gx * gx) + (gy * gy);
                            automatic int alpha = (imm32[7:0] == 8'd0) ? 32 : int'({24'd0, imm32[7:0]});
                            automatic int a2 = (alpha * alpha) >> 4;
                            automatic int denom = (dist2 >> 2) + a2 + 8;
                            automatic int ndf = (a2 * 180) / denom;
                            automatic int spec_i = (ndf > 190) ? 190 : ((ndf < 0) ? 0 : ndf);
                            automatic int sr = int'({24'd0, base_c[7:0]})   + spec_i;
                            automatic int sg = int'({24'd0, base_c[15:8]})  + ((spec_i * 245) >> 8);
                            automatic int sb = int'({24'd0, base_c[23:16]}) + ((spec_i * 230) >> 8);
                            automatic logic [7:0] cr = (sr > 255) ? 8'd255 : sr[7:0];
                            automatic logic [7:0] cg = (sg > 255) ? 8'd255 : sg[7:0];
                            automatic logic [7:0] cb = (sb > 255) ? 8'd255 : sb[7:0];
                            alu_res <= {96'd0, base_c[31:24], cb, cg, cr};
                            wb_en   <= 1'b1;
                            state   <= WRITEBACK;
                        end
                        8'h44: begin // IR_REFL_BLEND: 75% src0 RGBA8 + 25% reflection buffer pixel at imm32 + py*render_w + px
                            refl_tex  <= vrf[src0][31:0];
                            sram_req  <= 1'b1;
                            sram_we   <= 1'b0;
                            sram_addr <= imm32[17:0] + 18'((32'(vrf[src1][31:16]) * 32'(render_w)) + 32'(vrf[src1][15:0]));
                            state     <= REFL_WAIT;
                        end
                        8'h43: begin // IR_TEX_SAMPLE: Mipmapped 64x64->8x8 RGBA8 bilinear lookup at L1 0xC000 + imm32
                            automatic logic [2:0]  lod   = vrf[src0][63:61];
                            automatic logic [31:0] u_q16 = vrf[src0][31:0] >> lod;
                            automatic logic [31:0] v_q16 = {8'd0, vrf[src0][55:32]} >> lod;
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
                        8'h50: begin alu_res <= ($signed(vrf[src0][31:0]) < $signed(vrf[src1][31:0])) ? 128'hFFFFFFFF : 128'd0; wb_en <= 1; state <= WRITEBACK; end
                        8'h51: begin alu_res <= (vrf[imm32[7:0]][31:0] != 0) ? vrf[src0] : vrf[src1]; wb_en <= 1; state <= WRITEBACK; end
                        8'h52: begin pc <= pc + 10'd1 + imm32[9:0]; state <= FETCH; end
                        8'h53: begin if (vrf[src0][31:0] != 0) pc <= pc + 10'd1 + imm32[9:0]; state <= FETCH; end
                        8'h55: begin out_v254 <= vrf[254]; state <= FETCH; end
                        8'h5F: begin out_v254 <= vrf[254]; state <= HALTED; end
                        default: begin wave_fault <= 1; state <= HALTED; end
                    endcase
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
