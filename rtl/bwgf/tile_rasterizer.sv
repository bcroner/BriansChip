`timescale 1ns/1ps
// Tile rasterizer. Walks 8x8 tiles of each triangle's bounding box, one 8-pixel span at a time:
// 4x coverage with a top-left fill rule, perspective-correct colour and UV, optional shading of
// the span on the eight shader cores, then depth test, shadow modulation and blending per pixel.
//
// Edges are antialiased by coverage: the ROP colour word keeps, next to the RGBA value, the mask
// of samples already covered, so two triangles that share an edge fill it completely with no
// background showing through. Depth is written only where a pixel is fully covered and opaque.
//
// All SRAM buffers are indexed by window-local pixel; the framebuffer address uses the full target.
module tile_rasterizer (
    input  logic        clk,
    input  logic        rst_n,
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
    localparam logic [17:0] INST_BASE = 18'h08000, ROP_BASE = 18'h14000, REFL_BASE = 18'h18000, SHADOW_BASE = 18'h1C000, Z_BASE = 18'h20000;

    typedef enum logic [4:0] {
        IDLE, CLR_Z, CLR_C, CLR_S, CLR_R, INST_RD_REQ, INST_RD_LATCH, INST_RD_CAP,
        V_RD_REQ, V_RD_LATCH, V_RD_CAP, TRI_SETUP, TILE_ROW, TILE_WAIT_SHADE,
        Z_READ, Z_LATCH, Z_TEST, C_LATCH, C_CAP, S_CAP, BLEND, COLOR_WRITE, Z_WRITE, NEXT_LANE,
        NEXT_TRI, FINISH
    } state_t;

    state_t state;
    logic        clearing, shade, use_table;
    logic [15:0] tri_idx, total_tris, cur_inst, total_insts;
    logic signed [31:0] inst_dx, inst_dy, inst_dz;
    logic [15:0] inst_tint;
    logic [2:0]  v_word_idx;
    logic signed [31:0] vx [0:2], vy [0:2], vz [0:2], w_inv [0:2];
    logic signed [31:0] vu_q16 [0:2], vv_q16 [0:2];
    logic [31:0] vcol [0:2];
    logic        ccw;                       // sign of the triangle's area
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
    wire [31:0] cur_pidx = (32'(cur_py) * 32'(render_w)) + 32'(cur_px);
    wire [31:0] total_px = 32'(render_w) * 32'(render_h);

    function automatic logic [63:0] fb_addr(input logic [15:0] x, input logic [15:0] y);
        return fb_base + ({32'd0, ((32'(y) + 32'(win_y)) * 32'(fb_width)) + 32'(x) + 32'(win_x)} << 2);
    endfunction

    function automatic logic [7:0] blend_ch(input logic [7:0] src, input logic [7:0] dst, input logic [7:0] a);
        automatic logic [15:0] acc = ({8'd0, src} * {8'd0, a}) + ({8'd0, dst} * (16'd255 - {8'd0, a})) + 16'd127;
        return 8'(acc / 16'd255);
    endfunction

    function automatic logic signed [63:0] edge_fn(input logic signed [31:0] ax, ay, bx, by, px, py);
        return (64'(px) - 64'(ax)) * (64'(by) - 64'(ay)) - (64'(py) - 64'(ay)) * (64'(bx) - 64'(ax));
    endfunction

    // Inside test for one sample and one edge; a sample exactly on an edge belongs to one side only
    function automatic logic on_inside(input logic signed [63:0] e, input logic signed [31:0] dx, dy, input logic pos);
        automatic logic signed [63:0] s  = pos ? e : -e;
        automatic logic signed [31:0] ex = pos ? dx : -dx, ey = pos ? dy : -dy;
        return (s > 0) || (s == 0 && ((ey > 0) || (ey == 0 && ex < 0)));
    endfunction

    // Coverage of four rotated-grid samples at +-1/8 and +-3/8 pixel around the centre. They stay
    // inside the pixel, so a triangle never covers anything outside its bounding box.
    function automatic logic [3:0] coverage4(input logic signed [31:0] px, py);
        automatic int ox [0:3] = '{-1,  3, -3,  1};
        automatic int oy [0:3] = '{-3, -1,  1,  3};
        automatic logic [3:0] m;
        for (int k = 0; k < 4; k++) begin
            automatic logic signed [31:0] sx = (px <<< 3) + 32'sd4 + ox[k], sy = (py <<< 3) + 32'sd4 + oy[k];
            m[k] = 1'b1;
            for (int e = 0; e < 3; e++) begin
                automatic int a = e, b = (e == 2) ? 0 : (e + 1);
                if (!on_inside(edge_fn(vx[a] <<< 3, vy[a] <<< 3, vx[b] <<< 3, vy[b] <<< 3, sx, sy), vx[b] - vx[a], vy[b] - vy[a], ccw)) m[k] = 1'b0;
            end
        end
        return m;
    endfunction

    // Barycentric weights at the pixel centre, positive and clamped to the triangle
    function automatic logic [191:0] weights(input logic signed [31:0] px, py);
        automatic logic signed [31:0] sx = (px <<< 1) + 32'sd1, sy = (py <<< 1) + 32'sd1;
        automatic logic signed [63:0] w [0:2];
        for (int i = 0; i < 3; i++) begin
            automatic int a = (i == 2) ? 0 : (i + 1), b = (i == 0) ? 2 : (i - 1);
            w[i] = edge_fn(vx[a] <<< 1, vy[a] <<< 1, vx[b] <<< 1, vy[b] <<< 1, sx, sy);
            if (!ccw) w[i] = -w[i];
            if (w[i] < 0) w[i] = 64'sd0;
        end
        return {w[2], w[1], w[0]};
    endfunction

    function automatic logic signed [95:0] persp(input logic signed [95:0] w0, w1, w2, ws, input logic signed [31:0] a0, a1, a2);
        return (ws == 0) ? 96'(a0) : ((w0 * 96'(a0)) + (w1 * 96'(a1)) + (w2 * 96'(a2))) / ws;
    endfunction

    // {v, u} in Q16.16 at a pixel
    function automatic logic [63:0] uv_at(input logic signed [31:0] px, py);
        automatic logic [191:0] w = weights(px, py);
        automatic logic signed [95:0] w0 = 96'($signed(w[63:0])) * 96'(w_inv[0]), w1 = 96'($signed(w[127:64])) * 96'(w_inv[1]), w2 = 96'($signed(w[191:128])) * 96'(w_inv[2]);
        return {32'(persp(w0, w1, w2, w0 + w1 + w2, vv_q16[0], vv_q16[1], vv_q16[2])), 32'(persp(w0, w1, w2, w0 + w1 + w2, vu_q16[0], vu_q16[1], vu_q16[2]))};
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

    // Coverage and interpolated attributes of the current span
    logic        n_any;
    logic [3:0]  n_cov [0:7];
    logic [15:0] n_z   [0:7];
    logic [31:0] n_col [0:7];
    logic [63:0] n_uv  [0:7];
    // block-local temporaries below are never read before they are set, so no latch exists
    // verilator lint_off LATCH
    always_comb begin
        automatic logic [2:0] lod = 3'd0;
        n_any = 1'b0;
        for (int i = 0; i < 8; i++) begin
            automatic logic signed [31:0] px = $signed({16'd0, tx}) + i, py = $signed({16'd0, ty}) + $signed({29'd0, ry});
            n_cov[i] = 4'd0; n_z[i] = 16'hFFFF; n_col[i] = 32'd0; n_uv[i] = 64'd0;
            if (state == TILE_ROW && px < $signed({16'd0, render_w}) && py < $signed({16'd0, render_h})) n_cov[i] = coverage4(px, py);
            if (n_cov[i] != 4'd0) begin
                automatic logic [191:0] w = weights(px, py);
                automatic logic signed [95:0] b0 = 96'($signed(w[63:0])), b1 = 96'($signed(w[127:64])), b2 = 96'($signed(w[191:128]));
                automatic logic signed [95:0] w0 = b0 * 96'(w_inv[0]), w1 = b1 * 96'(w_inv[1]), w2 = b2 * 96'(w_inv[2]), ws = w0 + w1 + w2;
                for (int c = 0; c < 4; c++)
                    n_col[i][8*c +: 8] = 8'(persp(w0, w1, w2, ws, $signed({24'd0, vcol[0][8*c +: 8]}), $signed({24'd0, vcol[1][8*c +: 8]}), $signed({24'd0, vcol[2][8*c +: 8]})));
                n_z[i] = 16'(persp(b0, b1, b2, b0 + b1 + b2, vz[0], vz[1], vz[2]));
                if (shade) begin
                    automatic logic [63:0] uv = uv_at(px, py);
                    if (!n_any) lod = calc_lod(uv, uv_at(px + 32'sd1, py), uv_at(px, py + 32'sd1));   // one mip level per span
                    n_uv[i] = {lod, 5'd0, uv[55:32], uv[31:0]};
                end
                n_any = 1'b1;
            end
        end
    end
    // verilator lint_on LATCH

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; done <= 0; fb_wr_req <= 0; fb_wr_addr <= 0; fb_wr_data <= 0; tile_disp_req <= 0;
            sram_req <= 0; sram_we <= 0; sram_addr <= 0; sram_wdata <= 0; clearing <= 0; shade <= 0; use_table <= 0;
            tile_base_x <= 0; tile_base_y <= 0; tx <= 0; ty <= 0; ry <= 0; lx <= 0; cx <= 0; cy <= 0; clr_idx <= 0;
            tri_idx <= 0; total_tris <= 0; cur_inst <= 0; total_insts <= 1; inst_dx <= 0; inst_dy <= 0; inst_dz <= 0; inst_tint <= 0; v_word_idx <= 0;
            ccw <= 0; min_tx <= 0; max_tx <= 0; max_ty <= 0; src_rgba <= 0; dst_rgba <= 0; dst_mask <= 0; new_mask <= 0; new_opaque <= 0;
        end else begin
            done <= 0; fb_wr_req <= 0; tile_disp_req <= 0; sram_req <= 0; sram_we <= 0;
            case (state)
                IDLE: if (start) begin
                    automatic logic [31:0] vt = vert_count / 32'd3;
                    automatic logic [15:0] nv = (vt > 32'd65535) ? 16'hFFFF : vt[15:0];
                    automatic logic [15:0] ntris = (vert_count == 32'd0) ? mesh_tri_count :
                                                   (mesh_tri_count == 16'd0 || nv < mesh_tri_count) ? nv : mesh_tri_count;
                    tri_idx <= 16'd0; total_tris <= ntris; cur_inst <= 16'd0; v_word_idx <= 3'd0;
                    total_insts <= (inst_ctl[15:0] != 16'd0) ? inst_ctl[15:0] : 16'd1;
                    use_table   <= (inst_ctl[15:0] > 16'd1) || inst_ctl[18];
                    shade       <= shader_bound && (inst_ctl[16] || inst_ctl[17]);
                    inst_dx <= 32'sd0; inst_dy <= 32'sd0; inst_dz <= 32'sd0; inst_tint <= 16'd0;
                    clr_idx <= 32'd0; cx <= 16'd0; cy <= 16'd0; clearing <= clear_op;
                    if (clear_op) state <= clear_mask[0] ? CLR_Z : clear_mask[1] ? CLR_C : clear_mask[2] ? CLR_S : FINISH;
                    else if (inst_ctl[16]) state <= CLR_Z;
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
                        if (cx + 16'd1 == render_w) begin cx <= 16'd0; cy <= cy + 16'd1; end else cx <= cx + 16'd1;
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
                        vx[v_word_idx[2:1]]    <= $signed({16'd0, sram_rdata[15:0]})  + inst_dx - $signed({16'd0, win_x});
                        vy[v_word_idx[2:1]]    <= $signed({16'd0, sram_rdata[31:16]}) + inst_dy - $signed({16'd0, win_y});
                        vz[v_word_idx[2:1]]    <= $signed({16'd0, z_eff});
                        w_inv[v_word_idx[2:1]] <= 32'sd1073741824 / $signed({16'd0, z_eff});   // Q30 / Z = Q14 of 1/Z
                    end else begin
                        automatic logic [31:0] rc = sram_rdata[63:32];
                        vu_q16[v_word_idx[2:1]] <= $signed({8'd0, sram_rdata[15:0], 8'd0});    // Q8.8 -> Q16.16
                        vv_q16[v_word_idx[2:1]] <= $signed({8'd0, sram_rdata[31:16], 8'd0});
                        vcol[v_word_idx[2:1]]   <= (inst_tint == 16'd0) ? rc :
                            {rc[31:24], tint_ch(rc[23:16], inst_tint[14:10]), tint_ch(rc[15:8], inst_tint[9:5]), tint_ch(rc[7:0], inst_tint[4:0])};
                    end
                    if (v_word_idx == 3'd5) state <= TRI_SETUP; else begin v_word_idx <= v_word_idx + 3'd1; state <= V_RD_REQ; end
                end

                TRI_SETUP: begin
                    automatic logic signed [63:0] a2 = edge_fn(vx[0], vy[0], vx[1], vy[1], vx[2], vy[2]);
                    automatic logic signed [31:0] x0 = min3(vx[0], vx[1], vx[2]), x1 = max3(vx[0], vx[1], vx[2]);
                    automatic logic signed [31:0] y0 = min3(vy[0], vy[1], vy[2]), y1 = max3(vy[0], vy[1], vy[2]);
                    automatic logic signed [31:0] rw = $signed({16'd0, render_w}), rh = $signed({16'd0, render_h});
                    if (x0 < 0) x0 = 0; if (y0 < 0) y0 = 0; if (x1 >= rw) x1 = rw - 32'sd1; if (y1 >= rh) y1 = rh - 32'sd1;
                    ccw <= (a2 > 0);
                    min_tx <= {x0[15:3], 3'd0}; max_tx <= {x1[15:3], 3'd0}; max_ty <= {y1[15:3], 3'd0};
                    tx <= {x0[15:3], 3'd0}; ty <= {y0[15:3], 3'd0}; ry <= 3'd0; lx <= 3'd0;
                    state <= (a2 == 0 || x1 < x0 || y1 < y0) ? NEXT_TRI : TILE_ROW;
                end

                TILE_ROW: begin
                    tile_base_x <= tx; tile_base_y <= ty + 16'(ry);
                    lane_cov <= n_cov; lane_z <= n_z; lane_col <= n_col; tile_lane_uv <= n_uv; tile_lane_vcol <= n_col;
                    if (!n_any) begin lx <= 3'd7; state <= NEXT_LANE; end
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
                    src_rgba[31:24] <= 8'((16'(src_rgba[31:24]) * 16'(ca) + 16'd127) / 16'd255);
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
                        ry <= ry + 3'd1; state <= TILE_ROW;
                        if (ry == 3'd7) begin
                            if (tx < max_tx) tx <= tx + 16'd8;
                            else begin tx <= min_tx; if (ty < max_ty) ty <= ty + 16'd8; else state <= NEXT_TRI; end
                        end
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
        end
    end
endmodule
