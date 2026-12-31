`timescale 1ns/1ps

// Geometry unit. Mode 0 = Gaussian curvature, 1 = mean curvature, 3 = both (ddg_curvature),
// 2 = adaptive tessellation: a triangle whose edge-tension metric is large is split 1-to-4 with
// its edge midpoints pushed toward the camera; others are copied. The metric comes from edge
// extents, not from the curvature operators, and neighbours are not stitched.
module ddg_core (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        start,
    input  logic [1:0]  mode,
    input  logic [15:0] count,         // triangles (mode 2) or vertices (curvature modes)
    input  logic [17:0] mesh_vbo_addr, // mode 2: source VBO, SRAM word offset
    input  logic [17:0] arg0,          // mode 2: output VBO (0 = 0x00800); curvature: vertex table
    input  logic [17:0] arg1,          // curvature: half-edge table
    output logic        done,
    output logic        err,
    output logic [15:0] out_tris,      // triangles written by the last tessellation

    output logic [17:0] sram_raddr,
    input  logic [63:0] sram_rdata,
    output logic        sram_we,
    output logic [17:0] sram_waddr,
    output logic [63:0] sram_wdata
);

    typedef enum logic [3:0] {
        IDLE, RD_REQ, RD_LATCH, RD_CAP, EVAL_CURV, EMIT_VERTS, NEXT_TRI, FINISH
    } state_t;

    logic        curv_done, curv_err, curv_we, tess_done, tess_we, curv_active;
    logic [17:0] curv_raddr, curv_waddr, tess_raddr, tess_waddr;
    logic [63:0] curv_wdata, tess_wdata;
    ddg_curvature u_curv (
        .clk, .rst_n, .start(start && mode != 2'd2), .want_k(mode != 2'd1), .want_h(mode != 2'd0),
        .vert_count(count), .vert_base(arg0), .he_base(arg1), .done(curv_done), .err(curv_err),
        .sram_raddr(curv_raddr), .sram_rdata, .sram_we(curv_we), .sram_waddr(curv_waddr), .sram_wdata(curv_wdata)
    );
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) curv_active <= 1'b0; else if (start) curv_active <= (mode != 2'd2);
    assign done       = curv_done | tess_done;
    assign err        = curv_err;
    assign sram_raddr = curv_active ? curv_raddr : tess_raddr;
    assign sram_we    = curv_we | tess_we;
    assign sram_waddr = curv_we ? curv_waddr : tess_waddr;
    assign sram_wdata = curv_we ? curv_wdata : tess_wdata;

    state_t state;
    logic [15:0] tri_idx, total_tris;
    logic [2:0]  rd_word;
    logic [3:0]  emit_idx, emit_total;
    logic [17:0] wr_ptr;

    logic [15:0] vx [0:2], vy [0:2], vz [0:2], vu [0:2], vv [0:2];
    logic [31:0] vcol [0:2];
    logic [15:0] mx [0:2], my [0:2], mz [0:2], mu [0:2], mv [0:2];
    logic [31:0] mcol [0:2];
    logic        subdivide;

    function automatic logic [15:0] avg16(input logic [15:0] a, input logic [15:0] b);
        automatic logic [16:0] s = {1'b0, a} + {1'b0, b};
        return s[16:1];
    endfunction

    function automatic logic [7:0] avg_u8(input logic [7:0] a, input logic [7:0] b, input logic [7:0] boost);
        automatic logic [9:0] s = ({2'd0, a} + {2'd0, b}) >> 1;
        automatic logic [9:0] boosted = s + {2'd0, boost};
        return (boosted > 10'd255) ? 8'd255 : boosted[7:0];
    endfunction

    function automatic logic [31:0] blend_mid_rgba(input logic [31:0] c0, input logic [31:0] c1, input logic [7:0] boost);
        return {
            avg_u8(c0[31:24], c1[31:24], 8'd0),
            avg_u8(c0[23:16], c1[23:16], boost),
            avg_u8(c0[15:8],  c1[15:8],  boost),
            avg_u8(c0[7:0],   c1[7:0],   boost)
        };
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; tess_done <= 0; tess_we <= 0; tess_raddr <= 0; tess_waddr <= 0; tess_wdata <= 0;
            tri_idx <= 0; total_tris <= 0; rd_word <= 0; emit_idx <= 0; emit_total <= 0; wr_ptr <= 0;
            subdivide <= 0; out_tris <= 0;
        end else begin
            tess_done <= 0; tess_we <= 0;
            case (state)
                IDLE: if (start && mode == 2'd2) begin
                    out_tris   <= 16'd0;
                    tri_idx    <= 16'd0;
                    total_tris <= count;
                    wr_ptr     <= (arg0 != 18'd0) ? arg0 : 18'h00800;
                    rd_word    <= 3'd0;
                    state      <= (count == 16'd0) ? FINISH : RD_REQ;
                end

                RD_REQ: begin
                    tess_raddr <= mesh_vbo_addr + ({2'd0, tri_idx} * 18'd6) + {15'd0, rd_word};
                    state      <= RD_LATCH;
                end

                RD_LATCH: state <= RD_CAP;

                RD_CAP: begin
                    automatic int vi = {30'd0, rd_word[2:1]};
                    if (rd_word[0] == 1'b0) begin
                        vx[vi] <= sram_rdata[15:0];
                        vy[vi] <= sram_rdata[31:16];
                        vz[vi] <= sram_rdata[47:32];
                    end else begin
                        vu[vi]   <= sram_rdata[15:0];
                        vv[vi]   <= sram_rdata[31:16];
                        vcol[vi] <= sram_rdata[63:32];
                    end
                    if (rd_word == 3'd5) state <= EVAL_CURV;
                    else begin rd_word <= rd_word + 3'd1; state <= RD_REQ; end
                end

                EVAL_CURV: begin
                    // Edge-tension metric from the extents of two edges
                    automatic logic [15:0] dx01 = (vx[0] > vx[1]) ? (vx[0] - vx[1]) : (vx[1] - vx[0]);
                    automatic logic [15:0] dy01 = (vy[0] > vy[1]) ? (vy[0] - vy[1]) : (vy[1] - vy[0]);
                    automatic logic [15:0] dz01 = (vz[0] > vz[1]) ? (vz[0] - vz[1]) : (vz[1] - vz[0]);
                    automatic logic [15:0] dx12 = (vx[1] > vx[2]) ? (vx[1] - vx[2]) : (vx[2] - vx[1]);
                    automatic logic [15:0] dy12 = (vy[1] > vy[2]) ? (vy[1] - vy[2]) : (vy[2] - vy[1]);
                    automatic logic [15:0] dz12 = (vz[1] > vz[2]) ? (vz[1] - vz[2]) : (vz[2] - vz[1]);
                    automatic logic [17:0] kappa = (18'(dx01) + 18'(dy01) + 18'(dx12) + 18'(dy12)) + ((18'(dz01) + 18'(dz12)) >> 3);
                    automatic logic [15:0] disp_z = (kappa > 18'd200) ? 16'h0600 : {8'd0, kappa[7:0]};

                    // Compute 3 edge midpoints with normal-directed curvature displacement (-disp_z toward camera)
                    for (int e = 0; e < 3; e++) begin
                        automatic int n = (e == 2) ? 0 : (e + 1);
                        automatic logic [15:0] raw_z = avg16(vz[e], vz[n]);
                        mx[e]   <= avg16(vx[e], vx[n]);
                        my[e]   <= avg16(vy[e], vy[n]);
                        mz[e]   <= (raw_z > (disp_z + 16'h0400)) ? (raw_z - disp_z) : 16'h0400;
                        mu[e]   <= avg16(vu[e], vu[n]);
                        mv[e]   <= avg16(vv[e], vv[n]);
                        mcol[e] <= blend_mid_rgba(vcol[e], vcol[n], 8'd42); // Curvature ridge specular highlight
                    end

                    out_tris <= out_tris + ((kappa >= 18'd48) ? 16'd4 : 16'd1);
                    if (kappa >= 18'd48) begin
                        subdivide  <= 1'b1;
                        emit_total <= 4'd12; // 4 refined triangles * 3 vertices = 12 vertices (24 words)
                    end else begin
                        subdivide  <= 1'b0;
                        emit_total <= 4'd3;  // 1 unsplit triangle * 3 vertices = 3 vertices (6 words)
                    end
                    emit_idx <= 4'd0;
                    rd_word  <= 3'd0;
                    state    <= EMIT_VERTS;
                end

                EMIT_VERTS: begin
                    // Map emit_idx (0..11) to vertex (px, py, pz, pu, pv, pcol) across 4 sub-triangles:
                    // Tri 0: (V0, M0, M2), Tri 1: (M0, V1, M1), Tri 2: (M2, M1, V2), Tri 3: (M0, M1, M2)
                    automatic logic [15:0] ox_v, oy_v, oz_v, ou_v, ov_v;
                    automatic logic [31:0] ocol_v;
                    if (!subdivide) begin
                        case (emit_idx[1:0])
                            2'd0: begin ox_v=vx[0]; oy_v=vy[0]; oz_v=vz[0]; ou_v=vu[0]; ov_v=vv[0]; ocol_v=vcol[0]; end
                            2'd1: begin ox_v=vx[1]; oy_v=vy[1]; oz_v=vz[1]; ou_v=vu[1]; ov_v=vv[1]; ocol_v=vcol[1]; end
                            default: begin ox_v=vx[2]; oy_v=vy[2]; oz_v=vz[2]; ou_v=vu[2]; ov_v=vv[2]; ocol_v=vcol[2]; end
                        endcase
                    end else begin
                        case (emit_idx)
                            4'd0:  begin ox_v=vx[0]; oy_v=vy[0]; oz_v=vz[0]; ou_v=vu[0]; ov_v=vv[0]; ocol_v=vcol[0]; end
                            4'd1:  begin ox_v=mx[0]; oy_v=my[0]; oz_v=mz[0]; ou_v=mu[0]; ov_v=mv[0]; ocol_v=mcol[0]; end
                            4'd2:  begin ox_v=mx[2]; oy_v=my[2]; oz_v=mz[2]; ou_v=mu[2]; ov_v=mv[2]; ocol_v=mcol[2]; end
                            4'd3:  begin ox_v=mx[0]; oy_v=my[0]; oz_v=mz[0]; ou_v=mu[0]; ov_v=mv[0]; ocol_v=mcol[0]; end
                            4'd4:  begin ox_v=vx[1]; oy_v=vy[1]; oz_v=vz[1]; ou_v=vu[1]; ov_v=vv[1]; ocol_v=vcol[1]; end
                            4'd5:  begin ox_v=mx[1]; oy_v=my[1]; oz_v=mz[1]; ou_v=mu[1]; ov_v=mv[1]; ocol_v=mcol[1]; end
                            4'd6:  begin ox_v=mx[2]; oy_v=my[2]; oz_v=mz[2]; ou_v=mu[2]; ov_v=mv[2]; ocol_v=mcol[2]; end
                            4'd7:  begin ox_v=mx[1]; oy_v=my[1]; oz_v=mz[1]; ou_v=mu[1]; ov_v=mv[1]; ocol_v=mcol[1]; end
                            4'd8:  begin ox_v=vx[2]; oy_v=vy[2]; oz_v=vz[2]; ou_v=vu[2]; ov_v=vv[2]; ocol_v=vcol[2]; end
                            4'd9:  begin ox_v=mx[0]; oy_v=my[0]; oz_v=mz[0]; ou_v=mu[0]; ov_v=mv[0]; ocol_v=mcol[0]; end
                            4'd10: begin ox_v=mx[1]; oy_v=my[1]; oz_v=mz[1]; ou_v=mu[1]; ov_v=mv[1]; ocol_v=mcol[1]; end
                            default: begin ox_v=mx[2]; oy_v=my[2]; oz_v=mz[2]; ou_v=mu[2]; ov_v=mv[2]; ocol_v=mcol[2]; end
                        endcase
                    end

                    tess_we    <= 1'b1;
                    tess_waddr <= wr_ptr;
                    wr_ptr     <= wr_ptr + 18'd1;
                    if (rd_word[0] == 1'b0) begin
                        tess_wdata <= {16'd0, oz_v, oy_v, ox_v};
                        rd_word    <= 3'd1;
                    end else begin
                        tess_wdata <= {ocol_v, ov_v, ou_v};
                        rd_word    <= 3'd0;
                        if (emit_idx + 4'd1 >= emit_total) state <= NEXT_TRI;
                        else emit_idx <= emit_idx + 4'd1;
                    end
                end

                NEXT_TRI: begin
                    if (tri_idx + 16'd1 >= total_tris) state <= FINISH;
                    else begin tri_idx <= tri_idx + 16'd1; rd_word <= 3'd0; state <= RD_REQ; end
                end

                FINISH: begin tess_done <= 1'b1; state <= IDLE; end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
