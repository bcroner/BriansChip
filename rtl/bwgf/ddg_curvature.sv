`timescale 1ns/1ps
// Discrete curvature by half-edge walk. For each vertex v, visit every incident face and
// accumulate the corner angle, the cotangent Laplacian and the area:
//
//   Gaussian  K(v) = 2*pi - sum(angles)          (pi - sum on a boundary)     radians
//   Mean      H(v) = |sum over edges of (cot a + cot b)/2 * (x_j - x_v)| / (2 * A(v))
//             with A(v) = one third of the incident face area (0 on a boundary)
//
// the same definitions as BwgfManifold in BWGFGraphics. Results are Q16.16; positions are
// signed Q8.8, so H is in 1/position-units.
//
// Vertex table, one word per vertex: {first_he[15:0], z, y, x}; first_he = 0xFFFF if isolated.
//   A boundary vertex must start at its outgoing half-edge whose twin is 0xFFFF.
// Half-edge table, one word each: {30'b0, corner[1:0], twin[15:0], origin[15:0]}; the
//   half-edges of face f are 3f, 3f+1, 3f+2 and corner is the index mod 3.
module ddg_curvature #(
    parameter logic [17:0] K_BASE = 18'h04000,
    parameter logic [17:0] H_BASE = 18'h06000,
    parameter int          MAX_VERTS = 8192
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,
    input  logic        want_k,
    input  logic        want_h,
    input  logic [15:0] vert_count,
    input  logic [17:0] vert_base,
    input  logic [17:0] he_base,
    output logic        done,
    output logic        err,          // with done: too many vertices, or a walk that never closes
    output logic [17:0] sram_raddr,
    input  logic [63:0] sram_rdata,
    output logic        sram_we,
    output logic [17:0] sram_waddr,
    output logic [63:0] sram_wdata
);
    localparam logic [15:0] NONE = 16'hFFFF;
    localparam logic signed [39:0] PI_Q28 = 40'sd843314857;

    typedef enum logic [4:0] {
        IDLE, V_RD, V_CAP, HE_RD, HE_CAP, NX_CAP, PV_CAP, B_CAP, C_CAP, WAIT_MEM,
        GEOM, CROSS2, WAIT_LEN, WAIT_ANG, ACCUM, STEP, VERT_DONE, LSQ, WAIT_L, WAIT_H, WR_K, WR_H, NEXT_V, FINISH
    } state_t;
    state_t state, ret;

    logic [15:0] v, he0, he, org_b, org_c, twin_p;
    logic [8:0]  valence;
    logic        boundary, bad;
    logic signed [16:0] pv [0:2], pb [0:2], pc [0:2];
    logic signed [17:0] e1 [0:2], e2 [0:2], e3 [0:2];
    logic signed [36:0] cr [0:2];
    logic signed [37:0] dot_v, dot_b, dot_c;
    logic signed [39:0] ang_sum;
    logic [43:0]        len_sum;
    logic signed [61:0] lap [0:2];
    logic [31:0]        k_q16, h_q16;

    logic         len_go, len_done, ang_go, ang_done, div_go, divb_done, divc_done, lsq_go, lsq_done, hd_go, hd_done;
    logic [37:0]  len;
    logic [31:0]  ang;
    logic signed [57:0] cot_b, cot_c;
    logic [62:0]  lap_len;
    logic signed [73:0] h_div;
    logic         got_ang, got_div;

    wire [75:0] len2 = 76'(74'(cr[0]) * 74'(cr[0])) + 76'(74'(cr[1]) * 74'(cr[1])) + 76'(74'(cr[2]) * 74'(cr[2]));
    wire [125:0] lap2 = 126'(124'(lap[0]) * 124'(lap[0])) + 126'(124'(lap[1]) * 124'(lap[1])) + 126'(124'(lap[2]) * 124'(lap[2]));

    bwgf_seq_sqrt  #(.N(38)) u_len  (.clk, .rst_n, .start(len_go), .x(len2), .done(len_done), .root(len));
    bwgf_seq_atan2 #(.W(38)) u_ang  (.clk, .rst_n, .start(ang_go), .y(len), .x(dot_v), .done(ang_done), .angle_q28(ang));
    bwgf_seq_div   #(.W(58)) u_cotb (.clk, .rst_n, .start(div_go), .num({{4{dot_b[37]}}, dot_b, 16'd0}), .den({20'd0, len}), .done(divb_done), .quot(cot_b));
    bwgf_seq_div   #(.W(58)) u_cotc (.clk, .rst_n, .start(div_go), .num({{4{dot_c[37]}}, dot_c, 16'd0}), .den({20'd0, len}), .done(divc_done), .quot(cot_c));
    bwgf_seq_sqrt  #(.N(63)) u_lap  (.clk, .rst_n, .start(lsq_go), .x(lap2), .done(lsq_done), .root(lap_len));
    // H = |L| / (4A), 4A = 2/3 * len_sum in raw units; the Q8.8 scale adds a factor 256
    bwgf_seq_div   #(.W(74)) u_h    (.clk, .rst_n, .start(hd_go), .num({2'd0, 72'(lap_len) * 72'd384}), .den({30'd0, len_sum}), .done(hd_done), .quot(h_div));

    // Limits cotangents of needle triangles to +-32768
    function automatic logic signed [31:0] sat32(input logic signed [57:0] q);
        if (q >  58'sh7FFF_FFFF) return 32'sh7FFF_FFFF;
        if (q < -58'sh7FFF_FFFF) return -32'sh7FFF_FFFF;
        return q[31:0];
    endfunction
    function automatic logic signed [37:0] dot3(input logic signed [17:0] ax, ay, az, bx, by, bz);
        return (38'(ax) * 38'(bx)) + (38'(ay) * 38'(by)) + (38'(az) * 38'(bz));
    endfunction

    wire signed [31:0] cb = sat32(cot_b), cc = sat32(cot_c);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; ret <= IDLE; done <= 0; err <= 0; sram_raddr <= 0; sram_we <= 0; sram_waddr <= 0; sram_wdata <= 0;
            v <= 0; he0 <= 0; he <= 0; org_b <= 0; org_c <= 0; twin_p <= 0; valence <= 0; boundary <= 0; bad <= 0;
            dot_v <= 0; dot_b <= 0; dot_c <= 0; ang_sum <= 0; len_sum <= 0; k_q16 <= 0; h_q16 <= 0;
            len_go <= 0; ang_go <= 0; div_go <= 0; lsq_go <= 0; hd_go <= 0; got_ang <= 0; got_div <= 0;
        end else begin
            done <= 0; err <= 0; sram_we <= 0; len_go <= 0; ang_go <= 0; div_go <= 0; lsq_go <= 0; hd_go <= 0;
            case (state)
                IDLE: if (start) begin
                    v <= 0; bad <= (vert_count > 16'(MAX_VERTS));
                    state <= (vert_count == 0 || vert_count > 16'(MAX_VERTS)) ? FINISH : V_RD;
                end
                WAIT_MEM: state <= ret;                 // SRAM answers two cycles after the address
                V_RD: begin sram_raddr <= vert_base + 18'(v); ret <= V_CAP; state <= WAIT_MEM; end
                V_CAP: begin
                    for (int i = 0; i < 3; i++) begin pv[i] <= 17'($signed(sram_rdata[16*i +: 16])); lap[i] <= '0; end
                    he0 <= sram_rdata[63:48]; he <= sram_rdata[63:48];
                    ang_sum <= '0; len_sum <= '0; valence <= '0; boundary <= 1'b0;
                    state <= (sram_rdata[63:48] == NONE) ? VERT_DONE : HE_RD;
                end
                HE_RD: begin sram_raddr <= he_base + 18'(he); ret <= HE_CAP; state <= WAIT_MEM; end
                HE_CAP: begin
                    if (sram_rdata[31:16] == NONE) boundary <= 1'b1;
                    // next half-edge now, previous one after it
                    sram_raddr <= he_base + 18'(he) + ((sram_rdata[33:32] == 2'd2) ? -18'sd2 : 18'sd1);
                    org_c <= (sram_rdata[33:32] == 2'd0) ? (he + 16'd2) : (he - 16'd1);  // holds prev(he) until read
                    ret <= NX_CAP; state <= WAIT_MEM;
                end
                NX_CAP: begin org_b <= sram_rdata[15:0]; sram_raddr <= he_base + 18'(org_c); ret <= PV_CAP; state <= WAIT_MEM; end
                PV_CAP: begin org_c <= sram_rdata[15:0]; twin_p <= sram_rdata[31:16]; sram_raddr <= vert_base + 18'(org_b); ret <= B_CAP; state <= WAIT_MEM; end
                B_CAP: begin
                    for (int i = 0; i < 3; i++) pb[i] <= 17'($signed(sram_rdata[16*i +: 16]));
                    sram_raddr <= vert_base + 18'(org_c); ret <= C_CAP; state <= WAIT_MEM;
                end
                C_CAP: begin for (int i = 0; i < 3; i++) pc[i] <= 17'($signed(sram_rdata[16*i +: 16])); state <= GEOM; end
                GEOM: begin
                    for (int i = 0; i < 3; i++) begin
                        e1[i] <= 18'(pb[i]) - 18'(pv[i]); e2[i] <= 18'(pc[i]) - 18'(pv[i]); e3[i] <= 18'(pc[i]) - 18'(pb[i]);
                    end
                    state <= CROSS2;
                end
                CROSS2: begin
                    cr[0] <= (37'(e1[1]) * 37'(e2[2])) - (37'(e1[2]) * 37'(e2[1]));
                    cr[1] <= (37'(e1[2]) * 37'(e2[0])) - (37'(e1[0]) * 37'(e2[2]));
                    cr[2] <= (37'(e1[0]) * 37'(e2[1])) - (37'(e1[1]) * 37'(e2[0]));
                    dot_v <=  dot3(e1[0], e1[1], e1[2], e2[0], e2[1], e2[2]);
                    dot_b <= -dot3(e1[0], e1[1], e1[2], e3[0], e3[1], e3[2]);
                    dot_c <=  dot3(e2[0], e2[1], e2[2], e3[0], e3[1], e3[2]);
                    len_go <= 1'b1; state <= WAIT_LEN;
                end
                WAIT_LEN: if (len_done) begin
                    got_ang <= 0; got_div <= 0;
                    if (len == '0) state <= STEP;       // degenerate face: no area, no contribution
                    else begin ang_go <= 1'b1; div_go <= 1'b1; state <= WAIT_ANG; end
                end
                WAIT_ANG: begin
                    if (ang_done) got_ang <= 1'b1;
                    if (divb_done && divc_done) got_div <= 1'b1;
                    if (got_ang && got_div) state <= ACCUM;
                end
                ACCUM: begin
                    ang_sum <= ang_sum + $signed({8'd0, ang});
                    len_sum <= len_sum + 44'(len);
                    for (int i = 0; i < 3; i++) lap[i] <= lap[i] + (62'(cc) * 62'(e1[i])) + (62'(cb) * 62'(e2[i]));
                    state <= STEP;
                end
                STEP: begin                             // rotate about v: twin of the previous half-edge
                    valence <= valence + 9'd1;
                    if (twin_p == NONE) begin boundary <= 1'b1; state <= VERT_DONE; end
                    else if (twin_p == he0) state <= VERT_DONE;
                    else if (valence == 9'd255) begin bad <= 1'b1; state <= FINISH; end
                    else begin he <= twin_p; state <= HE_RD; end
                end
                VERT_DONE: begin
                    automatic logic signed [39:0] k28 = (boundary ? PI_Q28 : (PI_Q28 <<< 1)) - ang_sum + 40'sd2048;
                    k_q16 <= (he0 == NONE) ? 32'd0 : 32'($signed(k28[39:12]));
                    h_q16 <= 32'd0;
                    state <= (want_h && !boundary && len_sum != 0) ? LSQ : WR_K;
                end
                LSQ:    begin lsq_go <= 1'b1; state <= WAIT_L; end
                WAIT_L: if (lsq_done) begin hd_go <= 1'b1; state <= WAIT_H; end
                WAIT_H: if (hd_done) begin h_q16 <= (h_div > 74'sh7FFF_FFFF) ? 32'h7FFF_FFFF : h_div[31:0]; state <= WR_K; end
                WR_K: begin sram_we <= want_k; sram_waddr <= K_BASE + 18'(v); sram_wdata <= {32'd0, k_q16}; state <= WR_H; end
                WR_H: begin sram_we <= want_h; sram_waddr <= H_BASE + 18'(v); sram_wdata <= {32'd0, h_q16}; state <= NEXT_V; end
                NEXT_V: if (v + 16'd1 >= vert_count) state <= FINISH; else begin v <= v + 16'd1; state <= V_RD; end
                FINISH: begin done <= 1'b1; err <= bad; state <= IDLE; end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
