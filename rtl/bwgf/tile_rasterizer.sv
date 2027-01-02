`timescale 1ns/1ps
// Tile rasterizer. Walks 8x8 tiles of each triangle's bounding box, one 8-pixel span at a time:
// 4x coverage with a top-left fill rule, perspective-correct colour and UV, optional shading of
// the span on the eight shader cores, then depth test, shadow modulation and blending per pixel.
//
// Every interpolated value is a ratio of two sums that are linear in x and y, so they are set up
// once per triangle by multiplication and then only stepped by addition: PW[e], the edge function
// of edge e at the pixel centre, and T[k][j] = W_j * c[k][j], the share of vertex j in the
// numerator (or, for k = 0, the denominator) of attribute k. Multipliers and dividers are
// sequential (bwgf_seq_mul.sv), so nothing here takes longer than an addition or two per clock.
// Vertex coordinates, after the instance offset and the window, must lie within +-2^18.
//
// Edges are antialiased by coverage: the ROP colour word keeps, next to the RGBA value, the mask
// of samples already covered, so two triangles that share an edge fill it completely with no
// background showing through. Depth is written only where a pixel is fully covered and opaque.
//
// All SRAM buffers are indexed by window-local pixel; the framebuffer address uses the full target.
module tile_rasterizer (
    input  logic        clk,
    input  logic        rst_ni,        // reset as it arrives; rst_n below is its copy kept here
    input  logic        start,
    input  logic        clear_op,          // 1 = CMD_CLEAR, 0 = draw
    input  logic [2:0]  clear_mask,        // [0] depth, [1] colour, [2] shadow and reflection buffers
    input  logic [31:0] clear_rgba,
    input  logic [31:0] vert_count,        // 0 = the whole bound mesh
    input  logic [18:0] inst_ctl,          // [15:0] instances, [16] clear depth + shade, [17] shade, [18] use the table for one instance
    input  logic [17:0] mesh_vbo_addr,
    input  logic [15:0] mesh_tri_count,
    input  logic [63:0] fb_base,
    input  logic [15:0] fb_width,
    input  logic [15:0] win_x,
    input  logic [15:0] win_y,
    input  logic [15:0] render_w,
    input  logic [15:0] render_h,
    output logic        done,

    input  logic        shader_bound,
    output logic        tile_disp_req,
    output logic [15:0] tile_base_x,
    output logic [15:0] tile_base_y,
    output logic [63:0] tile_lane_uv [0:7],
    output logic [31:0] tile_lane_vcol [0:7],
    input  logic        tile_disp_done,
    input  logic [31:0] tile_lane_rgba [0:7],

    output logic        sram_req,
    output logic        sram_we,
    output logic [17:0] sram_addr,
    output logic [63:0] sram_wdata,
    input  logic [63:0] sram_rdata,

    output logic        fb_wr_req,
    output logic [63:0] fb_wr_addr,
    output logic [31:0] fb_wr_data,
    input  logic        fb_wr_ready
);
    // The block keeps its own copy of reset and of the window settings. Across the whole GPU these arrive over
    // millimetres of wire; from here they start a clock period beside the logic that uses them. Reset still
    // takes hold at once and lets go on a clock edge, one clock later than outside.
    logic rst_n;
    always_ff @(posedge clk or negedge rst_ni) if (!rst_ni) rst_n <= 1'b0; else rst_n <= 1'b1;
    logic [15:0] win_x_q, win_y_q, fb_width_q, render_w_q, render_h_q;
    always_ff @(posedge clk) begin win_x_q <= win_x; win_y_q <= win_y; fb_width_q <= fb_width; render_w_q <= render_w; render_h_q <= render_h; end
    localparam logic [17:0] INST_BASE = 18'h08000, ROP_BASE = 18'h14000, REFL_BASE = 18'h18000, SHADOW_BASE = 18'h1C000, Z_BASE = 18'h20000;
    localparam int AW  = 21;     // differences of two vertex coordinates, signed
    localparam int PWW = 46;     // edge functions
    localparam int CW  = 48;     // per-vertex constants: 1/z times an attribute
    localparam int TW  = 96;     // sums
    localparam int SW  = 72;     // their steps per pixel
    localparam int NK  = 8;      // 0 the denominator (1/z), 1 depth, 2..5 colour channels, 6 u, 7 v

    typedef enum logic [5:0] {
        IDLE, DRAW_DIV, CLR_Z, CLR_C, CLR_S, CLR_R, INST_RD_REQ, INST_RD_LATCH, INST_RD_CAP,
        V_RD_REQ, V_RD_LATCH, V_RD_CAP, TRI_WINV, TRI_EDGES, TRI_AREA, TRI_BASE, TRI_CONST, TRI_T0, TRI_SX, TRI_SY,
        SPAN_INIT, SPAN_WALK, SPAN_WAIT, TILE_LOD, TILE_ROW, TILE_WAIT_SHADE,
        Z_READ, Z_LATCH, Z_TEST, C_LATCH, C_CAP, S_CAP, BLEND, COLOR_WRITE, Z_WRITE, NEXT_LANE,
        STEP_A, STEP_B, STEP_C, STEP_LINE, NEXT_TRI, FINISH
    } state_t;

    state_t state;
    logic        clearing, shade, use_table, clr_first, vcnt_zero;
    logic [15:0] tri_idx, total_tris, cur_inst, total_insts, start_tris;
    logic signed [31:0] inst_dx, inst_dy, inst_dz;
    logic [15:0] inst_tint;
    logic [2:0]  v_word_idx;
    logic signed [31:0] vx [0:2], vy [0:2];
    logic [15:0] vz [0:2];
    logic [23:0] vu_q16 [0:2], vv_q16 [0:2];          // Q16.16 with 8 integer bits
    logic [31:0] vcol [0:2];
    logic        ccw;                       // sign of the triangle's area
    logic        bbox_empty;
    logic [15:0] min_tx, max_tx, max_ty;

    logic [15:0] tx, ty, cx, cy;
    logic [2:0]  ry, lx;
    logic [3:0]  lane_cov [0:7];
    logic [15:0] lane_z   [0:7];
    logic [31:0] lane_col [0:7];
    logic [31:0] clr_idx, src_rgba, dst_rgba;
    logic [3:0]  dst_mask, new_mask;
    logic        new_opaque;

    wire [15:0] cur_px = tx + 16'(lx), cur_py = ty + 16'(ry);
    wire [31:0] cur_pidx = (32'(cur_py) * 32'(render_w_q)) + 32'(cur_px);
    wire [31:0] total_px = 32'(render_w_q) * 32'(render_h_q);

    function automatic logic [63:0] fb_addr(input logic [15:0] x, input logic [15:0] y);
        return fb_base + ({32'd0, ((32'(y) + 32'(win_y_q)) * 32'(fb_width_q)) + 32'(x) + 32'(win_x_q)} << 2);
    endfunction

    // x / 255 for x < 65535, without a divider
    function automatic logic [7:0] div255(input logic [15:0] x);
        automatic logic [16:0] t = {1'b0, x} + 17'd1 + {9'd0, x[15:8]};
        return t[15:8];
    endfunction

    function automatic logic [7:0] blend_ch(input logic [7:0] src, input logic [7:0] dst, input logic [7:0] a);
        return div255(({8'd0, src} * {8'd0, a}) + ({8'd0, dst} * (16'd255 - {8'd0, a})) + 16'd127);
    endfunction

    function automatic logic [31:0] absdiff(input logic [31:0] a, input logic [31:0] b);
        return ($signed(a) > $signed(b)) ? (a - b) : (b - a);
    endfunction

    // Mip level from the largest texel step to the next pixel right or down
    function automatic logic [2:0] calc_lod(input logic [63:0] c, input logic [63:0] r, input logic [63:0] d);
        automatic logic [31:0] m = absdiff(c[31:0], r[31:0]), t;
        t = absdiff(c[63:32], r[63:32]); if (t > m) m = t;
        t = absdiff(c[31:0], d[31:0]);   if (t > m) m = t;
        t = absdiff(c[63:32], d[63:32]); if (t > m) m = t;
        return (m >= 32'h0008_0000) ? 3'd3 : (m >= 32'h0004_0000) ? 3'd2 : (m >= 32'h0002_0000) ? 3'd1 : 3'd0;
    endfunction

    function automatic logic [7:0] tint_ch(input logic [7:0] c, input logic [4:0] t);
        automatic logic [13:0] p = 14'(c) * (14'(t) + 14'(t[4]));      // 31 leaves the colour unchanged
        return 8'(p >> 5);
    endfunction

    // Source weight, 0..255, for covering samples m of a pixel whose samples prev are already covered:
    // at least m's share of the pixel, and enough to hand the source its share of the background
    function automatic logic [7:0] cov_alpha(input logic [3:0] m, input logic [3:0] prev);
        automatic logic [2:0]  all_n = 3'd0, new_n = 3'd0, free_n = 3'd4;
        automatic logic [10:0] a, b;
        for (int k = 0; k < 4; k++) begin all_n = all_n + 3'(m[k]); new_n = new_n + 3'(m[k] && !prev[k]); free_n = free_n - 3'(prev[k]); end
        a = (11'd255 * 11'(all_n)) >> 2;
        b = (11'd255 * 11'(new_n)) / 11'(free_n);        // free_n > 0: a full mask is stored as 0
        return 8'((a > b) ? a : b);
    endfunction

    function automatic logic signed [31:0] min3(input logic signed [31:0] a, b, c); return (a < b) ? ((a < c) ? a : c) : ((b < c) ? b : c); endfunction
    function automatic logic signed [31:0] max3(input logic signed [31:0] a, b, c); return (a > b) ? ((a > c) ? a : c) : ((b > c) ? b : c); endfunction

    // ---------------- 1/z of each vertex, and vertices / 3 at the start of a draw ----------------
    logic [2:0]  wi_start;
    logic [32:0] wi_num;
    logic [15:0] wi_den;
    logic [31:0] wi_q [0:2];
    logic [5:0]  wi_cnt;                    // clocks until the last of them is ready
    for (genvar g = 0; g < 3; g++) begin : gen_winv
        bwgf_seq_divu #(.NW(33), .QW(32)) u_div (.clk, .rst_n, .start(wi_start[g]), .num(wi_num), .den({17'd0, wi_den}), .quot(wi_q[g]));
    end
    wire [22:0] w_inv [0:2];                // Q30 / Z = Q14 of 1/Z, Z >= 256
    for (genvar g = 0; g < 3; g++) begin : gen_wq assign w_inv[g] = wi_q[g][22:0]; end

    // ---------------- per triangle: edges ----------------
    // Edge e runs from vertex e to vertex e + 1. With A = its rise and B = its run, its edge function at
    // the centre of pixel (x, y), in half-pixel units, is PW = 4 ((x - ax) A - (y - ay) B) + 2 (A - B).
    // Vertex j's weight is +-PW of the edge opposite to it, edge j + 1, clamped at 0.
    logic signed [AW-1:0]  ea [0:2], eb [0:2];
    logic signed [23:0]    kc [0:2][0:3];   // what a coverage sample adds to 2 PW
    logic signed [PWW-1:0] pw_line [0:2], pw_span [0:2], pw_cur [0:2];
    logic [CW-1:0]         cst [2:NK-1][0:2];
    logic [TW-1:0]         t_line [0:NK-1][0:2], t_span [0:NK-1][0:2], t_cur [0:NK-1][0:2];
    logic signed [SW-1:0]  t_sx [0:NK-1][0:2], t_sy [0:NK-1][0:2];

    function automatic int opp(input int j); return (j == 2) ? 0 : (j + 1); endfunction
    // sign extension to the widths of a multiplier's inputs
    function automatic logic signed [CW:0]    to_a(input logic signed [31:0] v);   return {{(CW-31){v[31]}}, v}; endfunction
    function automatic logic signed [PWW-1:0] to_b(input logic signed [AW-1:0] v); return {{(PWW-AW){v[AW-1]}}, v}; endfunction

    // 24 sequential multipliers, used in five rounds per triangle
    logic                  mul_start;
    logic [NK*3-1:0]       mul_busy;
    logic signed [CW:0]    mul_a [0:NK-1][0:2], mul_aq [0:NK-1][0:2];   // chosen by the state; a clock later, at the multiplier
    logic signed [PWW-1:0] mul_b [0:NK-1][0:2], mul_bq [0:NK-1][0:2];
    logic [TW-1:0]         mul_p [0:NK-1][0:2];
    for (genvar k = 0; k < NK; k++) begin : gen_mk
        for (genvar j = 0; j < 3; j++) begin : gen_mj
            bwgf_seq_mul #(.AW(CW + 1), .BW(PWW), .PW(TW)) u_mul (.clk, .rst_n, .start(mul_start), .a(mul_aq[k][j]), .b(mul_bq[k][j]),
                                                                 .busy(mul_busy[k*3+j]), .p(mul_p[k][j]));
        end
    end
    wire mul_done = !mul_start && (mul_busy == '0);
    always_ff @(posedge clk) for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin
        mul_aq[k][j] <= mul_a[k][j]; mul_bq[k][j] <= mul_b[k][j];    // a multiplier takes them a clock after start
    end

    always_comb begin
        for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin
            automatic logic [CW-1:0] c = (k == 0) ? CW'(w_inv[j]) : (k == 1) ? CW'(vz[j]) : cst[(k < 2) ? 2 : k][j];
            mul_a[k][j] = $signed({1'b0, c});
            mul_b[k][j] = '0;
            case (state)
                TRI_AREA: if (k == 0) begin       // twice the area: (x2 - x0)(y1 - y0) - (y2 - y0)(x1 - x0)
                    if (j == 0) begin mul_a[k][j] = to_a(vx[2] - vx[0]); mul_b[k][j] = to_b(ea[0]); end
                    if (j == 1) begin mul_a[k][j] = to_a(vy[2] - vy[0]); mul_b[k][j] = to_b(eb[0]); end
                end
                TRI_BASE:                         // the edge functions at the first tile's corner, and 1/z times each attribute
                    if (k == 0)      begin mul_a[k][j] = to_a($signed({16'd0, tx}) - vx[j]); mul_b[k][j] = to_b(ea[j]); end
                    else if (k == 1) begin mul_a[k][j] = to_a($signed({16'd0, ty}) - vy[j]); mul_b[k][j] = to_b(eb[j]); end
                    else begin
                        mul_a[k][j] = {{(CW-22){1'b0}}, w_inv[j]};
                        mul_b[k][j] = (k == 6) ? {{(PWW-24){1'b0}}, vu_q16[j]} : (k == 7) ? {{(PWW-24){1'b0}}, vv_q16[j]}
                                               : {{(PWW-8){1'b0}}, vcol[j][8*((k < 2) ? 0 : (k - 2)) +: 8]};
                    end
                TRI_T0:  mul_b[k][j] = ccw ? pw_line[opp(j)] : -pw_line[opp(j)];
                TRI_SX:  mul_b[k][j] = ccw ? (to_b(ea[opp(j)]) <<< 2) : -(to_b(ea[opp(j)]) <<< 2);
                TRI_SY:  mul_b[k][j] = ccw ? -(to_b(eb[opp(j)]) <<< 2) : (to_b(eb[opp(j)]) <<< 2);
                default: ;
            endcase
        end
    end

    // ---------------- per span: one lane per clock ----------------
    // Two steps per lane, with registers between. The first finds coverage and which weights count, and
    // adds the step down to the sums; the second, a clock later, adds the three weighted sums, starts the
    // lane's dividers and records the lane. In one step this was the slowest path left in the block.
    logic [3:0]  li;                        // lane being evaluated; lane 8 only feeds the mip level
    logic        any;
    logic [2:0]  first;                     // first covered lane
    logic [5:0]  wait_cnt;
    logic [3:0]  w_cov;
    logic [2:0]  w_pos, w_posd;
    logic        s_walk;                    // the second step has a lane: s_li
    logic [3:0]  s_li, s_cov;
    logic [2:0]  s_pos, s_posd;
    logic signed [PWW-1:0] wabs [0:2], s_wabs [0:2];
    logic [TW-1:0] s_t [0:NK-1][0:2], s_td [0:NK-1][0:2];
    logic [TW-1:0] w_num [0:NK-1], w_numd [0:NK-1];
    logic [PWW+1:0] w_denz;
    always_comb begin
        w_cov = 4'hF;
        for (int e = 0; e < 3; e++) begin
            // a sample exactly on an edge belongs to one side only
            automatic logic signed [AW-1:0] ex = ccw ? eb[e] : -eb[e], ey = ccw ? ea[e] : -ea[e];
            automatic logic tie = (ey > 0) || (ey == 0 && ex < 0);
            for (int s = 0; s < 4; s++) begin
                automatic logic signed [PWW:0] c = (PWW+1)'(pw_cur[e]) * 2 + (PWW+1)'(kc[e][s]);
                automatic logic signed [PWW:0] v = ccw ? c : -c;
                if (!((v > 0) || (v == 0 && tie))) w_cov[s] = 1'b0;
            end
        end
        if (li[3] || 16'(tx + 16'(li)) >= render_w_q || 16'(ty + 16'(ry)) >= render_h_q) w_cov = 4'd0;
        for (int j = 0; j < 3; j++) begin
            automatic logic signed [PWW-1:0] dn = pw_cur[opp(j)] - (to_b(eb[opp(j)]) <<< 2);        // one row down
            wabs[j]   = ccw ? pw_cur[opp(j)] : -pw_cur[opp(j)];
            w_pos[j]  = wabs[j] > 0;
            w_posd[j] = ccw ? (dn > 0) : (dn < 0);
        end
        w_denz = (s_pos[0] ? (PWW+2)'(s_wabs[0]) : '0) + (s_pos[1] ? (PWW+2)'(s_wabs[1]) : '0) + (s_pos[2] ? (PWW+2)'(s_wabs[2]) : '0);
        for (int k = 0; k < NK; k++) begin
            w_num[k]  = (s_pos[0] ? s_t[k][0] : '0) + (s_pos[1] ? s_t[k][1] : '0) + (s_pos[2] ? s_t[k][2] : '0);
            w_numd[k] = (s_posd[0] ? s_td[k][0] : '0) + (s_posd[1] ? s_td[k][1] : '0) + (s_posd[2] ? s_td[k][2] : '0);
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) s_walk <= 1'b0; else s_walk <= (state == SPAN_WALK);
    end
    always_ff @(posedge clk) begin
        s_li <= li; s_cov <= w_cov; s_pos <= w_pos; s_posd <= w_posd;
        for (int j = 0; j < 3; j++) s_wabs[j] <= wabs[j];
        for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin
            s_t[k][j] <= t_cur[k][j]; s_td[k][j] <= t_cur[k][j] + TW'(t_sy[k][j]);
        end
    end

    // The dividers of each lane: four colour channels and depth; u and v, also for the lane past the
    // end and for the pixel below the first covered one, which only the mip level needs
    wire         walking = s_walk;
    wire         lane_go = walking && (s_cov != 4'd0);
    wire         down_go = lane_go && !any;
    logic [7:0]  q_col [0:7][0:3];
    logic [15:0] q_z   [0:7];
    logic [23:0] q_u [0:8], q_v [0:8], q_ud, q_vd;
    logic [8:0]  den0;                      // the weights of a lane add up to nothing: take vertex 0's values
    logic        den0_d;
    logic [7:0]  denz0;
    for (genvar i = 0; i < 8; i++) begin : gen_lane
        wire go = lane_go && (s_li == 4'(i));
        for (genvar c = 0; c < 4; c++) begin : gen_ch
            bwgf_seq_divu #(.NW(TW), .QW(8)) u_col (.clk, .rst_n, .start(go), .num(w_num[2+c]), .den(w_num[0]), .quot(q_col[i][c]));
        end
        bwgf_seq_divu #(.NW(64), .QW(16)) u_z (.clk, .rst_n, .start(go), .num(w_num[1][63:0]), .den({{(62-PWW){1'b0}}, w_denz}), .quot(q_z[i]));
    end
    for (genvar i = 0; i < 9; i++) begin : gen_uv
        wire go = walking && shade && (s_li == 4'(i));
        bwgf_seq_divu #(.NW(TW), .QW(24)) u_u (.clk, .rst_n, .start(go), .num(w_num[6]), .den(w_num[0]), .quot(q_u[i]));
        bwgf_seq_divu #(.NW(TW), .QW(24)) u_v (.clk, .rst_n, .start(go), .num(w_num[7]), .den(w_num[0]), .quot(q_v[i]));
    end
    bwgf_seq_divu #(.NW(TW), .QW(24)) u_ud (.clk, .rst_n, .start(down_go && shade), .num(w_numd[6]), .den(w_numd[0]), .quot(q_ud));
    bwgf_seq_divu #(.NW(TW), .QW(24)) u_vd (.clk, .rst_n, .start(down_go && shade), .num(w_numd[7]), .den(w_numd[0]), .quot(q_vd));

    // {v, u} in Q16.16 of a lane, of the lane after the first covered one, and of the pixel below it
    function automatic logic [63:0] uv_of(input logic [3:0] i);
        return den0[i] ? {8'd0, vv_q16[0], 8'd0, vu_q16[0]} : {8'd0, q_v[i], 8'd0, q_u[i]};
    endfunction
    wire [63:0] uv_down = den0_d ? {8'd0, vv_q16[0], 8'd0, vu_q16[0]} : {8'd0, q_vd, 8'd0, q_ud};
    logic [2:0] span_lod_q;                 // held for TILE_ROW: the three quotients to a level is a clock's work
    wire [2:0]  span_lod = calc_lod(uv_of({1'b0, first}), uv_of({1'b0, first} + 4'd1), uv_down);   // one mip level per span

    // ---------------- stepping the sums from span to span ----------------
    wire               step_line = (state == STEP_LINE);
    logic [TW-1:0]     t_next [0:NK-1][0:2];
    logic signed [PWW-1:0] pw_next [0:2];
    always_comb begin
        for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin
            automatic logic [TW-1:0] x = step_line ? t_line[k][j] : t_span[k][j];
            case (state)
                STEP_A:  t_next[k][j] = x + (TW'(t_sx[k][j]) << 3);      // eight pixels right
                STEP_B:  t_next[k][j] = x - (TW'(t_sy[k][j]) << 3);      // eight rows up
                STEP_C:  t_next[k][j] = x + TW'(t_sy[k][j]);             // one row down
                default: t_next[k][j] = x + (TW'(t_sy[k][j]) << 3);      // eight rows down, from the start of the tile row
            endcase
        end
        for (int e = 0; e < 3; e++) begin
            automatic logic signed [PWW-1:0] x = step_line ? pw_line[e] : pw_span[e];
            case (state)
                STEP_A:  pw_next[e] = x + (to_b(ea[e]) <<< 5);
                STEP_B:  pw_next[e] = x + (to_b(eb[e]) <<< 5);
                STEP_C:  pw_next[e] = x - (to_b(eb[e]) <<< 2);
                default: pw_next[e] = x - (to_b(eb[e]) <<< 5);
            endcase
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; done <= 0; fb_wr_req <= 0; fb_wr_addr <= 0; fb_wr_data <= 0; tile_disp_req <= 0;
            sram_req <= 0; sram_we <= 0; sram_addr <= 0; sram_wdata <= 0; clearing <= 0; shade <= 0; use_table <= 0;
            tile_base_x <= 0; tile_base_y <= 0; tx <= 0; ty <= 0; ry <= 0; lx <= 0; cx <= 0; cy <= 0; clr_idx <= 0;
            tri_idx <= 0; total_tris <= 0; cur_inst <= 0; total_insts <= 1; inst_dx <= 0; inst_dy <= 0; inst_dz <= 0; inst_tint <= 0; v_word_idx <= 0;
            ccw <= 0; min_tx <= 0; max_tx <= 0; max_ty <= 0; src_rgba <= 0; dst_rgba <= 0; dst_mask <= 0; new_mask <= 0; new_opaque <= 0;
            clr_first <= 0; vcnt_zero <= 0; start_tris <= 0; bbox_empty <= 0; wi_start <= 0; wi_num <= 0; wi_den <= 0; wi_cnt <= 0;
            mul_start <= 0; li <= 0; any <= 0; first <= 0; wait_cnt <= 0; den0 <= 0; den0_d <= 0; denz0 <= 0;
        end else begin
            done <= 0; fb_wr_req <= 0; tile_disp_req <= 0; sram_req <= 0; sram_we <= 0; wi_start <= 0; mul_start <= 0;
            if (wi_cnt != 6'd0) wi_cnt <= wi_cnt - 6'd1;
            case (state)
                IDLE: if (start) begin
                    tri_idx <= 16'd0; cur_inst <= 16'd0; v_word_idx <= 3'd0;
                    total_insts <= (inst_ctl[15:0] != 16'd0) ? inst_ctl[15:0] : 16'd1;
                    use_table   <= (inst_ctl[15:0] > 16'd1) || inst_ctl[18];
                    shade       <= shader_bound && (inst_ctl[16] || inst_ctl[17]);
                    inst_dx <= 32'sd0; inst_dy <= 32'sd0; inst_dz <= 32'sd0; inst_tint <= 16'd0;
                    clr_idx <= 32'd0; cx <= 16'd0; cy <= 16'd0; clearing <= clear_op;
                    clr_first <= inst_ctl[16]; vcnt_zero <= (vert_count == 32'd0); start_tris <= mesh_tri_count;
                    if (clear_op) state <= clear_mask[0] ? CLR_Z : clear_mask[1] ? CLR_C : clear_mask[2] ? CLR_S : FINISH;
                    else begin wi_start <= 3'b001; wi_num <= {1'b0, vert_count}; wi_den <= 16'd3; wi_cnt <= 6'd33; state <= DRAW_DIV; end
                end
                DRAW_DIV: if (wi_cnt == 6'd0) begin               // triangles to draw: vertices / 3, at most the bound mesh
                    automatic logic [31:0] vt = wi_q[0];
                    automatic logic [15:0] nv = (vt > 32'd65535) ? 16'hFFFF : vt[15:0];
                    automatic logic [15:0] ntris = vcnt_zero ? start_tris : (start_tris == 16'd0 || nv < start_tris) ? nv : start_tris;
                    total_tris <= ntris;
                    if (clr_first) state <= CLR_Z;
                    else state <= (ntris == 16'd0) ? FINISH : INST_RD_REQ;
                end
                CLR_Z: if (clr_idx == total_px) begin
                        clr_idx <= 32'd0;
                        if (clearing) state <= clear_mask[1] ? CLR_C : clear_mask[2] ? CLR_S : FINISH;
                        else state <= (total_tris == 16'd0) ? FINISH : INST_RD_REQ;
                    end else begin
                        sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= Z_BASE + clr_idx[17:0]; sram_wdata <= 64'hFFFF; clr_idx <= clr_idx + 32'd1;
                    end
                CLR_C: if (clr_idx == total_px) begin clr_idx <= 32'd0; state <= clear_mask[2] ? CLR_S : FINISH; end
                    else if (fb_wr_ready && !fb_wr_req) begin
                        sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= ROP_BASE + clr_idx[17:0]; sram_wdata <= {32'd0, clear_rgba};
                        fb_wr_req <= 1'b1; fb_wr_addr <= fb_addr(cx, cy); fb_wr_data <= clear_rgba; clr_idx <= clr_idx + 32'd1;
                        if (cx + 16'd1 == render_w_q) begin cx <= 16'd0; cy <= cy + 16'd1; end else cx <= cx + 16'd1;
                    end
                CLR_S: begin sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= SHADOW_BASE + clr_idx[17:0]; sram_wdata <= 64'd0; state <= CLR_R; end
                CLR_R: begin
                    sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= REFL_BASE + clr_idx[17:0]; sram_wdata <= 64'd0; clr_idx <= clr_idx + 32'd1;
                    state <= (clr_idx + 32'd1 == total_px) ? FINISH : CLR_S;
                end

                INST_RD_REQ: if (!use_table) state <= V_RD_REQ;
                    else begin sram_req <= 1'b1; sram_addr <= INST_BASE + 18'(cur_inst); state <= INST_RD_LATCH; end
                INST_RD_LATCH: state <= INST_RD_CAP;
                INST_RD_CAP: begin
                    inst_dx <= 32'($signed(sram_rdata[15:0])); inst_dy <= 32'($signed(sram_rdata[31:16])); inst_dz <= 32'($signed(sram_rdata[47:32]));
                    inst_tint <= sram_rdata[63:48]; state <= V_RD_REQ;
                end

                V_RD_REQ: begin sram_req <= 1'b1; sram_addr <= mesh_vbo_addr + (18'(tri_idx) * 18'd6) + 18'(v_word_idx); state <= V_RD_LATCH; end
                V_RD_LATCH: state <= V_RD_CAP;
                V_RD_CAP: begin
                    if (!v_word_idx[0]) begin
                        automatic logic signed [31:0] tz = $signed({16'd0, sram_rdata[47:32]}) + inst_dz;
                        automatic logic [15:0] z_eff = (tz < 32'sd256) ? 16'h0100 : ((tz > 32'sd65535) ? 16'hFFFF : tz[15:0]);
                        vx[v_word_idx[2:1]] <= $signed({16'd0, sram_rdata[15:0]})  + inst_dx - $signed({16'd0, win_x_q});
                        vy[v_word_idx[2:1]] <= $signed({16'd0, sram_rdata[31:16]}) + inst_dy - $signed({16'd0, win_y_q});
                        vz[v_word_idx[2:1]] <= z_eff;
                        wi_start <= 3'b001 << v_word_idx[2:1]; wi_num <= 33'd1073741824; wi_den <= z_eff; wi_cnt <= 6'd33;
                    end else begin
                        automatic logic [31:0] rc = sram_rdata[63:32];
                        vu_q16[v_word_idx[2:1]] <= {sram_rdata[15:0], 8'd0};                    // Q8.8 -> Q16.16
                        vv_q16[v_word_idx[2:1]] <= {sram_rdata[31:16], 8'd0};
                        vcol[v_word_idx[2:1]]   <= (inst_tint == 16'd0) ? rc :
                            {rc[31:24], tint_ch(rc[23:16], inst_tint[14:10]), tint_ch(rc[15:8], inst_tint[9:5]), tint_ch(rc[7:0], inst_tint[4:0])};
                    end
                    if (v_word_idx == 3'd5) state <= TRI_EDGES; else begin v_word_idx <= v_word_idx + 3'd1; state <= V_RD_REQ; end
                end

                // Triangle setup: edges and bounding box; area; edge functions at the first tile and the constants
                // c = 1/z * attribute; then the sums' values at the first tile, and their steps right and down
                TRI_EDGES: begin
                    automatic logic signed [31:0] x0 = min3(vx[0], vx[1], vx[2]), x1 = max3(vx[0], vx[1], vx[2]);
                    automatic logic signed [31:0] y0 = min3(vy[0], vy[1], vy[2]), y1 = max3(vy[0], vy[1], vy[2]);
                    automatic logic signed [31:0] rw = $signed({16'd0, render_w_q}), rh = $signed({16'd0, render_h_q});
                    if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0; if (x1 >= rw) x1 = rw - 32'sd1; if (y1 >= rh) y1 = rh - 32'sd1;
                    for (int e = 0; e < 3; e++) begin
                        ea[e] <= AW'(vy[opp(e)] - vy[e]); eb[e] <= AW'(vx[opp(e)] - vx[e]);
                    end
                    min_tx <= {x0[15:3], 3'd0}; max_tx <= {x1[15:3], 3'd0}; max_ty <= {y1[15:3], 3'd0};
                    tx <= {x0[15:3], 3'd0}; ty <= {y0[15:3], 3'd0}; ry <= 3'd0; lx <= 3'd0;
                    bbox_empty <= (x1 < x0 || y1 < y0);
                    mul_start <= 1'b1; state <= TRI_AREA;
                end
                TRI_AREA: if (mul_done) begin
                    automatic logic signed [TW-1:0] a2 = $signed(mul_p[0][0]) - $signed(mul_p[0][1]);
                    ccw <= (a2 > 0);
                    if (a2 == 0 || bbox_empty) state <= NEXT_TRI;
                    else state <= TRI_WINV;
                end
                TRI_WINV: if (wi_cnt == 6'd0) begin mul_start <= 1'b1; state <= TRI_BASE; end
                TRI_BASE: if (mul_done) begin
                    for (int e = 0; e < 3; e++) begin
                        automatic logic signed [PWW-1:0] pw = ((PWW'(mul_p[0][e]) - PWW'(mul_p[1][e])) <<< 2) + ((PWW'(ea[e]) - PWW'(eb[e])) <<< 1);
                        pw_line[e] <= pw; pw_span[e] <= pw;
                        kc[e][0] <= -24'(ea[e]) + 24'(eb[e]) * 3;             // samples at (-1, -3), (3, -1), (-3, 1), (1, 3) eighths
                        kc[e][1] <=  24'(ea[e]) * 3 + 24'(eb[e]);
                        kc[e][2] <= -24'(ea[e]) * 3 - 24'(eb[e]);
                        kc[e][3] <=  24'(ea[e]) - 24'(eb[e]) * 3;
                    end
                    for (int k = 2; k < NK; k++) for (int j = 0; j < 3; j++) cst[k][j] <= mul_p[k][j][CW-1:0];
                    state <= TRI_CONST;
                end
                TRI_CONST: begin mul_start <= 1'b1; state <= TRI_T0; end
                TRI_T0: if (mul_done) begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin t_line[k][j] <= mul_p[k][j]; t_span[k][j] <= mul_p[k][j]; end
                    mul_start <= 1'b1; state <= TRI_SX;
                end
                TRI_SX: if (mul_done) begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) t_sx[k][j] <= SW'(mul_p[k][j]);
                    mul_start <= 1'b1; state <= TRI_SY;
                end
                TRI_SY: if (mul_done) begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) t_sy[k][j] <= SW'(mul_p[k][j]);
                    state <= SPAN_INIT;
                end

                // One span: walk its lanes, starting each covered lane's dividers; wait for them; hand over
                SPAN_INIT: begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) t_cur[k][j] <= t_span[k][j];
                    for (int e = 0; e < 3; e++) pw_cur[e] <= pw_span[e];
                    li <= 4'd0; any <= 1'b0; state <= SPAN_WALK;
                end
                SPAN_WALK: begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) t_cur[k][j] <= t_cur[k][j] + TW'(t_sx[k][j]);
                    for (int e = 0; e < 3; e++) pw_cur[e] <= pw_cur[e] + (to_b(ea[e]) <<< 2);
                    li <= li + 4'd1;
                    if (li == (shade ? 4'd8 : 4'd7)) begin wait_cnt <= shade ? 6'd24 : 6'd16; state <= SPAN_WAIT; end
                end
                SPAN_WAIT: if (s_walk) ;                               // the last lane is in its second step
                    else if (!any || wait_cnt == 6'd0) state <= TILE_LOD; else wait_cnt <= wait_cnt - 6'd1;

                TILE_LOD: begin span_lod_q <= span_lod; state <= TILE_ROW; end
                TILE_ROW: begin
                    tile_base_x <= tx; tile_base_y <= ty + 16'(ry);
                    for (int i = 0; i < 8; i++) begin
                        automatic logic hit = (lane_cov[i] != 4'd0);
                        automatic logic [31:0] col = den0[i] ? vcol[0] : {q_col[i][3], q_col[i][2], q_col[i][1], q_col[i][0]};
                        automatic logic [63:0] uv = uv_of(4'(i));
                        lane_z[i]         <= !hit ? 16'hFFFF : denz0[i] ? vz[0] : q_z[i];
                        lane_col[i]       <= hit ? col : 32'd0;
                        tile_lane_vcol[i] <= hit ? col : 32'd0;
                        tile_lane_uv[i]   <= (hit && shade) ? {span_lod_q, 5'd0, uv[55:32], uv[31:0]} : 64'd0;
                    end
                    if (!any) begin lx <= 3'd7; state <= NEXT_LANE; end
                    else begin lx <= 3'd0; tile_disp_req <= shade; state <= shade ? TILE_WAIT_SHADE : Z_READ; end
                end
                TILE_WAIT_SHADE: if (tile_disp_done) begin
                    for (int i = 0; i < 8; i++) lane_col[i] <= tile_lane_rgba[i];
                    state <= Z_READ;
                end

                // One pixel: read Z, then colour and shadow back to back, blend, write colour, write Z
                Z_READ: if (lane_cov[lx] == 4'd0 || lane_col[lx][31:24] == 8'd0) state <= NEXT_LANE;
                    else begin sram_req <= 1'b1; sram_addr <= Z_BASE + cur_pidx[17:0]; state <= Z_LATCH; end
                Z_LATCH: begin sram_req <= 1'b1; sram_addr <= ROP_BASE + cur_pidx[17:0]; state <= Z_TEST; end
                Z_TEST: begin
                    sram_req <= 1'b1; sram_addr <= SHADOW_BASE + cur_pidx[17:0];
                    state <= (lane_z[lx] < ((sram_rdata[15:0] == 16'd0) ? 16'hFFFF : sram_rdata[15:0])) ? C_LATCH : NEXT_LANE;
                end
                C_LATCH: begin dst_rgba <= sram_rdata[31:0]; dst_mask <= sram_rdata[35:32]; state <= C_CAP; end
                C_CAP: begin       // shadow count 0..4 darkens receivers at z >= 0x3000
                    automatic logic [31:0] sc = lane_col[lx];
                    automatic logic [2:0]  sh = (lane_z[lx] >= 16'h3000) ? sram_rdata[2:0] : 3'd0;
                    automatic logic [15:0] kr = (sh == 3'd0) ? 16'd256 : (sh == 3'd1) ? 16'd216 : (sh == 3'd2) ? 16'd178 : (sh == 3'd3) ? 16'd142 : 16'd104;
                    automatic logic [15:0] kg = (sh == 3'd0) ? 16'd256 : (sh == 3'd1) ? 16'd218 : (sh == 3'd2) ? 16'd182 : (sh == 3'd3) ? 16'd148 : 16'd112;
                    automatic logic [15:0] kb = (sh == 3'd0) ? 16'd256 : (sh == 3'd1) ? 16'd224 : (sh == 3'd2) ? 16'd194 : (sh == 3'd3) ? 16'd164 : 16'd134;
                    src_rgba <= {sc[31:24], 8'((16'(sc[23:16]) * kb) >> 8), 8'((16'(sc[15:8]) * kg) >> 8), 8'((16'(sc[7:0]) * kr) >> 8)};
                    state <= S_CAP;
                end
                S_CAP: begin       // fold coverage into alpha
                    automatic logic [3:0] m  = dst_mask | lane_cov[lx];
                    automatic logic [7:0] ca = cov_alpha(lane_cov[lx], dst_mask);
                    new_opaque <= (src_rgba[31:24] == 8'hFF) && (m == 4'hF);
                    new_mask   <= (m == 4'hF) ? 4'd0 : (src_rgba[31:24] == 8'hFF) ? m : dst_mask;
                    src_rgba[31:24] <= div255(16'(src_rgba[31:24]) * 16'(ca) + 16'd127);
                    state <= BLEND;
                end
                BLEND: begin
                    for (int c = 0; c < 3; c++) src_rgba[8*c +: 8] <= blend_ch(src_rgba[8*c +: 8], dst_rgba[8*c +: 8], src_rgba[31:24]);
                    src_rgba[31:24] <= 8'hFF; state <= COLOR_WRITE;
                end
                COLOR_WRITE: if (fb_wr_ready) begin
                    sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= ROP_BASE + cur_pidx[17:0]; sram_wdata <= {28'd0, new_mask, src_rgba};
                    fb_wr_req <= 1'b1; fb_wr_addr <= fb_addr(cur_px, cur_py); fb_wr_data <= src_rgba;
                    state <= new_opaque ? Z_WRITE : NEXT_LANE;
                end
                Z_WRITE: begin sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= Z_BASE + cur_pidx[17:0]; sram_wdata <= {48'd0, lane_z[lx]}; state <= NEXT_LANE; end

                NEXT_LANE: if (lx != 3'd7) begin lx <= lx + 3'd1; state <= Z_READ; end
                    else begin
                        ry <= ry + 3'd1;
                        if (ry != 3'd7) state <= STEP_C;
                        else if (tx < max_tx) begin tx <= tx + 16'd8; state <= STEP_A; end
                        else begin tx <= min_tx; if (ty < max_ty) begin ty <= ty + 16'd8; state <= STEP_LINE; end else state <= NEXT_TRI; end
                    end
                // the sums follow: to the next tile (right eight, up eight, down one), the next row, or the next row of tiles
                STEP_A, STEP_B, STEP_C, STEP_LINE: begin
                    for (int k = 0; k < NK; k++) for (int j = 0; j < 3; j++) begin
                        t_span[k][j] <= t_next[k][j];
                        if (step_line) t_line[k][j] <= t_next[k][j];
                    end
                    for (int e = 0; e < 3; e++) begin
                        pw_span[e] <= pw_next[e];
                        if (step_line) pw_line[e] <= pw_next[e];
                    end
                    state <= (state == STEP_A) ? STEP_B : (state == STEP_B) ? STEP_C : SPAN_INIT;
                end
                NEXT_TRI: begin
                    v_word_idx <= 3'd0;
                    if (tri_idx + 16'd1 < total_tris) begin tri_idx <= tri_idx + 16'd1; state <= V_RD_REQ; end
                    else if (cur_inst + 16'd1 < total_insts) begin cur_inst <= cur_inst + 16'd1; tri_idx <= 16'd0; state <= INST_RD_REQ; end
                    else state <= FINISH;
                end
                FINISH: begin done <= 1; state <= IDLE; end
                default: state <= IDLE;
            endcase
            // the second step of a lane, a clock after SPAN_WALK looked at it
            if (s_walk) begin
                if (!s_li[3]) begin lane_cov[s_li[2:0]] <= s_cov; denz0[s_li[2:0]] <= (w_denz == '0); end
                den0[s_li] <= (w_num[0] == '0);
                if (down_go) begin any <= 1'b1; first <= s_li[2:0]; den0_d <= (w_numd[0] == '0); end
            end
        end
    end
endmodule
