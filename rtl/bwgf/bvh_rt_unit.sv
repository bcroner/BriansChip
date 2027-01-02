`timescale 1ns/1ps
// BVH ray tracer. One ray at a time: iterative stack traversal, exact integer slab and
// Moller-Trumbore tests (no rounding, so BVH and brute force agree on every ray), closest hit.
//
// Colour pass (max_bounces >= 1): one ray per pixel, starting at that pixel's x, y. By default it
//   starts on the receiver plane z = 0x5000 and heads for the viewer, which is what a floor sees
//   (the reflection buffer). With from_camera it starts at z = 0 and heads into the scene, so the
//   picture has the rasterizer's depth order. Each hit reflects about the
//   triangle's own normal and is mixed by Schlick Fresnel (F0 = 0.25). max_bounces counts path
//   segments: 1 = primary rays only, 2 = one reflection. Results go to the framebuffer, the
//   reflection buffer and the ROP colour buffer (so later draws blend over them).
// Shadow pass (max_bounces == 0): four any-hit rays per pixel from the receiver plane z = 0x5000
//   toward two lights; writes the hit count, 0..4, to the shadow mask.
module bvh_rt_unit (
    input  logic        clk,
    input  logic        rst_ni,        // reset as it arrives; rst_n below is its copy kept here

    input  logic        start,
    input  logic [15:0] width,         // rendered window, pixels
    input  logic [15:0] height,
    input  logic [15:0] win_x,         // window position inside the render target
    input  logic [15:0] win_y,
    input  logic [15:0] fb_width,      // full render target
    input  logic [15:0] fb_height,
    input  logic        from_camera,   // colour pass: 0 = look from the receiver plane, 1 = from the viewer
    input  logic [31:0] max_bounces,
    input  logic [17:0] mesh_vbo_addr,
    input  logic [15:0] mesh_tri_count,
    input  logic [63:0] fb_base,
    output logic        done,
    output logic [31:0] ray_counter,   // running total since reset

    // BVH node n is the word pair at 0x10000 + 2n:
    //   w0 = {left_hi[7:0], right_hi[7:0], min_z, min_y, min_x}
    //   w1 = {left_lo[7:0], leaf, right_lo[6:0], max_z, max_y, max_x}
    // Inner node: child ids left[15:0], right[14:0]. Leaf: first triangle, triangle count.
    // An all-zero w1 in node 0 means "no tree": every triangle is tested.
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
    logic [15:0] win_x_q, win_y_q, fb_width_q;
    always_ff @(posedge clk) begin win_x_q <= win_x; win_y_q <= win_y; fb_width_q <= fb_width; end
    typedef enum logic [5:0] {
        IDLE, RAY_GEN,
        BVH_POP, BVH_RD0_REQ, BVH_RD0_WT, BVH_RD0_CAP, BVH_RD1_WT, BVH_RD1_CAP, BVH_BOX1, BVH_BOX2, BVH_BOX3, BVH_TEST,
        TRI_RD_REQ, TRI_RD_LATCH, TRI_RD_CAP, MT_EDGE, MT_CROSS, MT_CROSS2, MT_DOTS, MT_SUM, MT_ABS, MT_NEAR, MT_CMP, MT_TEST,
        RAY_DONE, NRM_SCALE, NRM_MUL, NRM_DOT, DIV_POINT, WT_POINT, DIV_DIR, WT_DIR, BOUNCE,
        WRITE_OUT, WRITE_ROP, NEXT_PIXEL, FINISH
    } state_t;

    state_t state;
    logic [15:0] px, py, tri_idx, tri_end, total_tris, skip_tri, best_tri;
    logic [2:0]  rd_word;
    logic [31:0] bounce_idx;
    logic [2:0]  shadow_sample, shadow_hits;
    logic        hit_any, shadow_mode;

    logic [15:0] bvh_stack [0:31];
    logic [5:0]  bvh_sp;
    logic [15:0] cur_node, w0_hi;
    logic signed [63:0] box_min [0:2];

    logic signed [63:0] o [0:2], d [0:2];
    logic signed [63:0] best_t, best_det;           // closest hit: t = best_t / best_det, both > 0
    logic signed [63:0] n [0:2], n_raw [0:2];
    logic [31:0]        hit_rgba;
    logic [17:0]        accum [0:2];                // Q8.8 colour
    logic [8:0]         thru;                       // path weight, Q8

    logic signed [63:0] vtx [0:2][0:2];             // [vertex][axis]
    logic [31:0]        vcol [0:2];

    function automatic logic signed [63:0] u16s(input logic [15:0] v); return $signed({48'd0, v}); endfunction
    // Positions carry 3 fraction bits, so that reflection origins keep sub-unit precision
    function automatic logic signed [63:0] pos(input logic [15:0] v); return $signed({45'd0, v, 3'd0}); endfunction

    function automatic [31:0] avg3_rgba(input logic [31:0] c0, input logic [31:0] c1, input logic [31:0] c2);
        automatic logic [9:0] r = ({2'd0, c0[7:0]}   + {2'd0, c1[7:0]}   + {2'd0, c2[7:0]})   / 10'd3;
        automatic logic [9:0] g = ({2'd0, c0[15:8]}  + {2'd0, c1[15:8]}  + {2'd0, c2[15:8]})  / 10'd3;
        automatic logic [9:0] b = ({2'd0, c0[23:16]} + {2'd0, c1[23:16]} + {2'd0, c2[23:16]}) / 10'd3;
        return {8'hFF, b[7:0], g[7:0], r[7:0]};
    endfunction

    // Schlick Fresnel, F0 = 0.25, indexed by the top bits of cos^2; Q8
    function automatic logic [8:0] fresnel(input logic [3:0] c2);
        case (c2)
            4'd0: return 9'd137;
            4'd1: return 9'd95;
            4'd2: return 9'd80;
            4'd3: return 9'd72;
            4'd4: return 9'd68;
            4'd5: return 9'd66;
            4'd6: return 9'd65;
            4'd7: return 9'd65;
            4'd8: return 9'd64;
            4'd9: return 9'd64;
            4'd10: return 9'd64;
            4'd11: return 9'd64;
            4'd12: return 9'd64;
            4'd13: return 9'd64;
            4'd14: return 9'd64;
            4'd15: return 9'd64;
            default: return 9'd64;
        endcase
    endfunction

    // Slab test without division: on each axis the ray is inside for t in [lo/|d|, hi/|d|];
    // the three intervals must overlap at some t >= 0. It works on the node's second word as captured,
    // in three steps, each ending in registers: the differences, the products, the comparisons.
    logic [63:0] w1;
    logic signed [63:0] bmax [0:2], lo_c [0:2], hi_c [0:2], ad_c [0:2], lo [0:2], hi [0:2], ad [0:2];
    logic signed [63:0] bl [0:2][0:2], bh [0:2][0:2];          // lo[i]*ad[j], hi[j]*ad[i]
    logic box_hit_c, box_hit;
    always_comb begin
        bmax[0] = pos(w1[15:0]); bmax[1] = pos(w1[31:16]); bmax[2] = pos(w1[47:32]);
        for (int i = 0; i < 3; i++) begin
            lo_c[i] = (d[i] >= 0) ? (box_min[i] - o[i]) : (o[i] - bmax[i]);
            hi_c[i] = (d[i] >= 0) ? (bmax[i] - o[i])    : (o[i] - box_min[i]);
            ad_c[i] = (d[i] >= 0) ? d[i] : -d[i];
        end
        box_hit_c = 1'b1;
        for (int i = 0; i < 3; i++) if (hi[i] < 0 || (ad[i] == 0 && lo[i] > 0)) box_hit_c = 1'b0;
        for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++)
            if (i != j && ad[i] != 0 && ad[j] != 0 && (bl[i][j] > bh[i][j])) box_hit_c = 1'b0;
    end
    always_ff @(posedge clk) begin
        if (state == BVH_BOX1) for (int i = 0; i < 3; i++) begin lo[i] <= lo_c[i]; hi[i] <= hi_c[i]; ad[i] <= ad_c[i]; end
        if (state == BVH_BOX2) for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++)
            if (i != j) begin bl[i][j] <= lo[i] * ad[j]; bh[i][j] <= hi[j] * ad[i]; end
        if (state == BVH_BOX3) box_hit <= box_hit_c;
    end

    // Moller-Trumbore over the captured triangle. Every step ends in registers and holds at most one
    // multiplication, one sum or one wide comparison: the edges; the products of the cross products (and of
    // the triangle's normal); their differences; the products of the four dot products; their sums; signs and
    // the hit test; the products that compare this hit with the closest so far; that comparison; the verdict.
    logic signed [63:0] e1 [0:2], e2 [0:2], tv [0:2], pv [0:2], qv [0:2], nx [0:2];
    logic signed [63:0] pa [0:2], pb [0:2], qa [0:2], qb [0:2], na [0:2], nb [0:2];   // cross-product terms
    logic signed [63:0] dp [0:3][0:2];                                                 // dot-product terms
    logic signed [63:0] det, unum, vnum, tnum, sdet, stnum;
    logic signed [127:0] near_l, near_r;
    logic tri_hit, closer, hit_q, closer_q;
    always_comb begin
        tri_hit = (det > 0 && unum >= 0 && vnum >= 0 && (unum + vnum) <= det && tnum > 0) ||
                  (det < 0 && unum <= 0 && vnum <= 0 && (unum + vnum) >= det && tnum < 0);
        closer = !hit_any || (near_l < near_r);
    end
    always_ff @(posedge clk) begin
        if (state == MT_EDGE) for (int i = 0; i < 3; i++) begin
            e1[i] <= vtx[1][i] - vtx[0][i]; e2[i] <= vtx[2][i] - vtx[0][i]; tv[i] <= o[i] - vtx[0][i];
        end
        if (state == MT_CROSS) for (int i = 0; i < 3; i++) begin       // axis i needs axes i+1 and i+2
            automatic int j = (i + 1) % 3, k = (i + 2) % 3;
            pa[i] <= d[j]*e2[k];  pb[i] <= d[k]*e2[j];
            qa[i] <= tv[j]*e1[k]; qb[i] <= tv[k]*e1[j];
            na[i] <= e1[j]*e2[k]; nb[i] <= e1[k]*e2[j];
        end
        if (state == MT_CROSS2) for (int i = 0; i < 3; i++) begin
            pv[i] <= pa[i] - pb[i]; qv[i] <= qa[i] - qb[i]; nx[i] <= na[i] - nb[i];
        end
        if (state == MT_DOTS) for (int i = 0; i < 3; i++) begin
            dp[0][i] <= e1[i]*pv[i]; dp[1][i] <= tv[i]*pv[i]; dp[2][i] <= d[i]*qv[i]; dp[3][i] <= e2[i]*qv[i];
        end
        if (state == NRM_MUL) for (int i = 0; i < 3; i++) begin
            dp[0][i] <= d[i]*n[i]; dp[1][i] <= n[i]*n[i]; dp[2][i] <= d[i]*d[i];
        end
        if (state == MT_SUM) begin
            det  <= dp[0][0] + dp[0][1] + dp[0][2]; unum <= dp[1][0] + dp[1][1] + dp[1][2];
            vnum <= dp[2][0] + dp[2][1] + dp[2][2]; tnum <= dp[3][0] + dp[3][1] + dp[3][2];
        end
        if (state == MT_ABS) begin
            sdet <= (det < 0) ? -det : det; stnum <= (det < 0) ? -tnum : tnum;
            hit_q <= tri_hit && tri_idx != skip_tri;
        end
        if (state == MT_NEAR) begin near_l <= 128'(stnum) * 128'(best_det); near_r <= 128'(best_t) * 128'(sdet); end
        if (state == MT_CMP)  closer_q <= closer;
    end

    // Reflection maths: four sequential dividers, used first for the hit point, then the direction
    localparam int DW = 84;
    logic div_go; logic [3:0] div_done; logic signed [DW-1:0] div_num [0:3], div_den [0:3], div_q [0:3];
    genvar g;
    generate for (g = 0; g < 4; g++) begin : gen_div
        bwgf_seq_div #(.W(DW)) u_div (.clk, .rst_n, .start(div_go), .num(div_num[g]), .den(div_den[g]), .done(div_done[g]), .quot(div_q[g]));
    end endgenerate
    logic signed [63:0] dn, nn, dd;
    // Shift the normal until its largest component has 16 bits
    wire big_n = (n[0] > 64'sd65535) || (n[0] < -64'sd65535) || (n[1] > 64'sd65535) || (n[1] < -64'sd65535) || (n[2] > 64'sd65535) || (n[2] < -64'sd65535);
    wire small_n = (n[0] < 64'sd32768) && (n[0] > -64'sd32768) && (n[1] < 64'sd32768) && (n[1] > -64'sd32768) && (n[2] < 64'sd32768) && (n[2] > -64'sd32768);

    wire [31:0] pidx     = (32'(py) * 32'(width)) + 32'(px);
    wire [31:0] fb_pidx  = ((32'(py) + 32'(win_y_q)) * 32'(fb_width_q)) + 32'(px) + 32'(win_x_q);
    wire [31:0] out_rgba = {8'hFF, sat8(accum[2]), sat8(accum[1]), sat8(accum[0])};
    function automatic logic [7:0] sat8(input logic [17:0] a); return (a[17:16] != 2'd0) ? 8'd255 : a[15:8]; endfunction

    wire signed [63:0] gx = u16s(px) + u16s(win_x_q), gy = u16s(py) + u16s(win_y_q);

    task automatic new_ray();
        hit_any <= 1'b0; bvh_stack[0] <= 16'd0; bvh_sp <= 6'd1; ray_counter <= ray_counter + 32'd1; state <= BVH_POP;
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; done <= 0; ray_counter <= 0;
            sram_req <= 0; sram_we <= 0; sram_addr <= 0; sram_wdata <= 0; fb_wr_req <= 0; fb_wr_addr <= 0; fb_wr_data <= 0;
            px <= 0; py <= 0; tri_idx <= 0; tri_end <= 0; total_tris <= 0; skip_tri <= 0; best_tri <= 0; rd_word <= 0; bounce_idx <= 0;
            shadow_sample <= 0; shadow_hits <= 0; hit_any <= 0; shadow_mode <= 0; bvh_sp <= 0; cur_node <= 0; w0_hi <= 0;
            hit_rgba <= 0; thru <= 0; w1 <= 0; best_t <= 0; best_det <= 64'sd1; div_go <= 0; dn <= 0; nn <= 0; dd <= 0;
        end else begin
            done <= 0; sram_req <= 0; sram_we <= 0; fb_wr_req <= 0; div_go <= 0;
            case (state)
                IDLE: if (start) begin
                    px <= 0; py <= 0; shadow_mode <= (max_bounces == 32'd0);
                    total_tris <= mesh_tri_count;
                    state      <= (width == 0 || height == 0) ? FINISH : RAY_GEN;
                end

                RAY_GEN: begin
                    bounce_idx <= 0; shadow_sample <= 0; shadow_hits <= 0; thru <= 9'd256; skip_tri <= 16'hFFFF;
                    for (int i = 0; i < 3; i++) accum[i] <= 18'd0;
                    o[0] <= gx <<< 3; o[1] <= gy <<< 3; o[2] <= (from_camera && !shadow_mode) ? 64'sd0 : 64'sd163840; d[2] <= (from_camera && !shadow_mode) ? 64'sd16384 : -64'sd16384;
                    if (shadow_mode) begin d[0] <= -64'sd14; d[1] <= -64'sd18; end
                    else begin       // rays fan out from just below the target's centre
                        d[0] <= (gx - u16s(fb_width_q >> 1)) >>> 2;
                        d[1] <= (gy - u16s(fb_height >> 1) - u16s(fb_height >> 4) - u16s(fb_height >> 5)) >>> 2;
                    end
                    new_ray();
                end

                BVH_POP: if (bvh_sp == 6'd0) begin
                        if (!shadow_mode) state <= RAY_DONE;
                        else if (shadow_sample == 3'd3) state <= WRITE_OUT;
                        else begin
                            shadow_sample <= shadow_sample + 3'd1;
                            case (shadow_sample)
                                3'd0:    begin d[0] <= -64'sd6; d[1] <= -64'sd10; end // key light, second sample
                                3'd1:    begin d[0] <=  64'sd9; d[1] <= -64'sd13; end // fill light
                                default: begin d[0] <= 64'sd15; d[1] <= -64'sd7;  end // fill light, second sample
                            endcase
                            new_ray();
                        end
                    end else begin
                        cur_node <= bvh_stack[5'(bvh_sp - 6'd1)]; bvh_sp <= bvh_sp - 6'd1; state <= BVH_RD0_REQ;
                    end

                BVH_RD0_REQ: begin sram_req <= 1'b1; sram_addr <= 18'h10000 + {4'd0, cur_node[12:0], 1'b0}; state <= BVH_RD0_WT; end
                BVH_RD0_WT:  state <= BVH_RD0_CAP;
                BVH_RD0_CAP: begin
                    for (int i = 0; i < 3; i++) box_min[i] <= pos(sram_rdata[16*i +: 16]);
                    w0_hi <= sram_rdata[63:48];
                    sram_req <= 1'b1; sram_addr <= sram_addr + 18'd1; state <= BVH_RD1_WT;
                end
                BVH_RD1_WT:  state <= BVH_RD1_CAP;
                BVH_RD1_CAP: begin w1 <= sram_rdata; state <= BVH_BOX1; end
                BVH_BOX1: state <= BVH_BOX2;
                BVH_BOX2: state <= BVH_BOX3;
                BVH_BOX3: state <= BVH_TEST;
                BVH_TEST: begin
                    automatic logic [15:0] left  = {w0_hi[15:8], w1[63:56]};
                    automatic logic [15:0] right = {1'b0, w0_hi[7:0], w1[54:48]};
                    rd_word <= 3'd0;
                    if (total_tris == 16'd0) state <= BVH_POP;
                    else if (cur_node == 16'd0 && w1 == 64'd0) begin tri_idx <= 16'd0; tri_end <= total_tris; state <= TRI_RD_REQ; end
                    else if (!box_hit) state <= BVH_POP;
                    else if (w1[55]) begin tri_idx <= left; tri_end <= left + right; state <= (right == 16'd0) ? BVH_POP : TRI_RD_REQ; end
                    else begin
                        if (bvh_sp < 6'd30 && left > cur_node && right > cur_node) begin   // children follow parents, so traversal always ends
                            bvh_stack[bvh_sp[4:0]] <= right; bvh_stack[5'(bvh_sp + 6'd1)] <= left; bvh_sp <= bvh_sp + 6'd2;
                        end
                        state <= BVH_POP;
                    end
                end

                TRI_RD_REQ:   begin sram_req <= 1'b1; sram_addr <= mesh_vbo_addr + (18'(tri_idx) * 18'd6) + 18'(rd_word); state <= TRI_RD_LATCH; end
                TRI_RD_LATCH: state <= TRI_RD_CAP;
                TRI_RD_CAP: begin
                    if (!rd_word[0]) for (int i = 0; i < 3; i++) vtx[rd_word[2:1]][i] <= pos(sram_rdata[16*i +: 16]);
                    else vcol[rd_word[2:1]] <= sram_rdata[63:32];
                    if (rd_word == 3'd5) state <= MT_EDGE; else begin rd_word <= rd_word + 3'd1; state <= TRI_RD_REQ; end
                end

                MT_EDGE:   state <= MT_CROSS;
                MT_CROSS:  state <= MT_CROSS2;
                MT_CROSS2: state <= MT_DOTS;
                MT_DOTS:   state <= MT_SUM;
                MT_SUM:    state <= MT_ABS;
                MT_ABS:    state <= MT_NEAR;
                MT_NEAR:  state <= MT_CMP;
                MT_CMP:   state <= MT_TEST;
                MT_TEST: begin
                    state <= BVH_POP;
                    if (hit_q && shadow_mode) begin shadow_hits <= shadow_hits + 3'd1; bvh_sp <= 6'd0; end
                    else begin
                        if (hit_q && closer_q) begin
                            hit_any <= 1'b1; best_t <= stnum; best_det <= sdet; best_tri <= tri_idx;
                            hit_rgba <= avg3_rgba(vcol[0], vcol[1], vcol[2]);
                            n_raw[0] <= nx[0]; n_raw[1] <= nx[1]; n_raw[2] <= nx[2];
                        end
                        if (tri_idx + 16'd1 < tri_end) begin tri_idx <= tri_idx + 16'd1; rd_word <= 3'd0; state <= TRI_RD_REQ; end
                    end
                end

                RAY_DONE: if (!hit_any) begin                          // sky
                        accum[0] <= accum[0] + (18'(thru) * 18'd28); accum[1] <= accum[1] + (18'(thru) * 18'd56); accum[2] <= accum[2] + (18'(thru) * 18'd110);
                        state <= WRITE_OUT;
                    end else if (bounce_idx + 32'd1 >= max_bounces) begin
                        for (int i = 0; i < 3; i++) accum[i] <= accum[i] + (18'(thru) * 18'(hit_rgba[8*i +: 8]));
                        state <= WRITE_OUT;
                    end else begin n[0] <= n_raw[0]; n[1] <= n_raw[1]; n[2] <= n_raw[2]; state <= NRM_SCALE; end

                NRM_SCALE: for (int i = 0; i < 3; i++) if (big_n) n[i] <= n[i] >>> 1; else if (small_n) n[i] <= n[i] <<< 1; else state <= NRM_MUL;
                NRM_MUL: state <= NRM_DOT;                             // the nine products, then their sums
                NRM_DOT: begin
                    dn <= dp[0][0] + dp[0][1] + dp[0][2]; nn <= dp[1][0] + dp[1][1] + dp[1][2]; dd <= dp[2][0] + dp[2][1] + dp[2][2];
                    state <= DIV_POINT;
                end
                DIV_POINT: begin                                       // o + d*t, and cos^2 = dn^2 / (dd*nn) in Q8
                    for (int i = 0; i < 3; i++) begin div_num[i] <= DW'(d[i]) * DW'(best_t); div_den[i] <= DW'(best_det); end
                    div_num[3] <= (DW'(dn) * DW'(dn)) <<< 8; div_den[3] <= DW'(dd) * DW'(nn);
                    div_go <= 1'b1; state <= WT_POINT;
                end
                WT_POINT: if (div_done[0]) begin
                    automatic logic [8:0] f = fresnel((div_q[3] >= DW'(256)) ? 4'd15 : div_q[3][7:4]);
                    for (int i = 0; i < 3; i++) begin
                        o[i]     <= o[i] + 64'(div_q[i]) + ((dn > 0) ? -(n[i] >>> 14) : (n[i] >>> 14));   // and up to half a unit off the surface
                        accum[i] <= accum[i] + 18'((27'(thru) * (27'd256 - 27'(f)) * 27'(hit_rgba[8*i +: 8])) >> 8);
                    end
                    thru <= 9'((18'(thru) * 18'(f)) >> 8);
                    state <= DIV_DIR;
                end
                DIV_DIR: begin                                         // d - 2 (d.n) n / (n.n)
                    for (int i = 0; i < 3; i++) begin div_num[i] <= (DW'(dn) * DW'(n[i])) <<< 1; div_den[i] <= DW'(nn); end
                    div_go <= 1'b1; state <= WT_DIR;
                end
                WT_DIR: if (div_done[0]) begin for (int i = 0; i < 3; i++) d[i] <= d[i] - 64'(div_q[i]); state <= BOUNCE; end
                BOUNCE: begin bounce_idx <= bounce_idx + 32'd1; skip_tri <= best_tri; new_ray(); end

                WRITE_OUT: if (shadow_mode) begin
                        sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= 18'h1C000 + pidx[17:0]; sram_wdata <= {61'd0, shadow_hits}; state <= NEXT_PIXEL;
                    end else if (fb_wr_ready) begin
                        sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= 18'h18000 + pidx[17:0]; sram_wdata <= {32'd0, out_rgba};
                        fb_wr_req <= 1'b1; fb_wr_addr <= fb_base + ({32'd0, fb_pidx} << 2); fb_wr_data <= out_rgba; state <= WRITE_ROP;
                    end
                WRITE_ROP: begin sram_req <= 1'b1; sram_we <= 1'b1; sram_addr <= 18'h14000 + pidx[17:0]; sram_wdata <= {32'd0, out_rgba}; state <= NEXT_PIXEL; end

                NEXT_PIXEL: begin
                    state <= RAY_GEN;
                    if (px + 16'd1 >= width) begin
                        px <= 16'd0;
                        if (py + 16'd1 >= height) state <= FINISH; else py <= py + 16'd1;
                    end else px <= px + 16'd1;
                end
                FINISH: begin done <= 1'b1; state <= IDLE; end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
