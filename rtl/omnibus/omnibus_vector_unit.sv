// 32 x 512-bit vector register file and the RVV subset the binary translator emits
// (LMUL = 1, unmasked, SEW 8/16/32/64, inactive and tail elements left undisturbed).
// Floating-point element operations are computed outside, in the hart's FPU, and written through fp_*.
// The guest port maps x86 YMM / ARM Q registers onto the file through omnibus_vector_bridge.
module omnibus_vector_unit (
    input  logic         clk,
    input  logic         rst_n,

    // vector ALU operation: hold alu_start until alu_done. Operands are latched, the result is
    // computed, and it is written in the cycle alu_done is high.
    input  logic         alu_start,
    output logic         alu_done,
    input  logic [31:0]  inst,
    input  logic [63:0]  rs1_in,
    input  logic [1:0]   sew,            // 0..3 = 8..64 bits
    input  logic [6:0]   vl,
    output logic [63:0]  scalar_out,     // vmv.x.s, valid with alu_done

    // load / store data
    input  logic         ld_we,
    input  logic [63:0]  ld_strb,
    input  logic [511:0] ld_data,
    output logic [511:0] st_data,        // register named by inst[11:7]

    // floating point: operands out, finished register in
    output logic [511:0] vs1_data,
    output logic [511:0] vs2_data,
    input  logic         fp_we,
    input  logic [511:0] fp_wdata,
    input  logic [511:0] fp_wmask,

    // guest register window
    input  logic [1:0]   guest_isa,
    input  logic [4:0]   guest_vreg_idx,
    input  logic         guest_vreg_we,
    input  logic [255:0] guest_vreg_wdata,
    output logic [255:0] guest_vreg_rdata
);
    logic [511:0] vrf [0:31];
    logic [5:0]   f6;
    logic [2:0]   f3;
    logic [511:0] vs2, vs1, vd, op1;
    assign f6      = iq[31:26];
    assign f3      = iq[14:12];
    assign st_data  = vrf[inst[11:7]];
    assign vs1_data = vrf[inst[19:15]];
    assign vs2_data = vrf[inst[24:20]];

    // step 1: latch operands and instruction; step 2: broadcast the scalar, size the slide;
    // step 3: compute into alu_q and alu_m; step 4: write. Multiplication takes two steps more, for
    // the partial products and their sums.
    logic [2:0]   step;
    logic [31:0]  iq;
    logic [1:0]   sewq;
    logic [6:0]   vlq;
    logic [63:0]  rs1v, vrf0_mask;
    logic [511:0] wdata, wmask, alu_q, alu_m, op1_c;
    logic [9:0]   slide_c;
    assign alu_done = alu_start && (step == (is_mul ? 3'd5 : 3'd3));
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) step <= 3'd0;
        else        step <= (alu_start && !alu_done) ? step + 3'd1 : 3'd0;
    end
    always_ff @(posedge clk) begin
        if (alu_start && step == 3'd0) begin
            vs2 <= vs2_data; vs1 <= vs1_data; vd <= st_data; rs1v <= rs1_in; vrf0_mask <= vrf[0][63:0];
            iq <= inst; sewq <= sew; vlq <= vl;
        end
        if (step == 3'd1) begin op1 <= op1_c; slide_bits <= slide_c; end
        if (step >= 3'd2) begin alu_q <= wdata; alu_m <= wmask; end
    end

    logic [63:0] simm, sc;
    logic        is_vv, is_mv_s_x, to_scalar, is_red, is_mask, is_mul, is_merge, is_ext;
    assign simm      = {{59{iq[19]}}, iq[19:15]};
    logic        is_shift;                                  // shift amounts are unsigned immediates
    assign is_shift  = (f6 == 6'b100101) || (f6 == 6'b101000) || (f6 == 6'b101001);
    assign sc        = (f3 != 3'b011) ? rs1v : is_shift ? {59'd0, iq[19:15]} : simm;
    assign is_vv     = (f3 == 3'b000) || (f3 == 3'b010);
    assign is_mv_s_x = (f3[2] && f3[1:0] != 2'b00) && (f6 == 6'b010000);     // vmv.s.x, vfmv.s.f
    assign to_scalar = !f3[2] && (f3[1:0] == 2'b01 || f3[1:0] == 2'b10) && (f6 == 6'b010000);   // vmv.x.s, vfmv.f.s write no vector
    assign is_red    = (f3 == 3'b010) && (f6 == 6'b000000);
    assign is_mul    = (f3[1:0] == 2'b10) && (f6 == 6'b100101);
    assign is_mask   = (f3[1:0] != 2'b10) && (f6[5:3] == 3'b011);
    assign is_ext    = (f3 == 3'b010) && (f6 == 6'b010010);
    assign is_merge  = (f6 == 6'b010111) && !iq[25];

    // broadcast the scalar / immediate operand
    always_comb begin
        case (sewq)
            2'd0:    op1_c = {64{sc[7:0]}};
            2'd1:    op1_c = {32{sc[15:0]}};
            2'd2:    op1_c = {16{sc[31:0]}};
            default: op1_c = {8{sc}};
        endcase
        if (is_vv) op1_c = vs1;
    end

    // slides: the amount is unsigned (rs1 or uimm5)
    logic [63:0]  slide_amt;
    logic [9:0]   slide_bits;
    logic         slide_big;
    logic [511:0] slid_up, slid_dn, up_keep;
    assign slide_amt  = (f3 == 3'b011) ? {59'd0, iq[19:15]} : rs1v;
    assign slide_big  = (slide_amt >= (64'd64 >> sewq));
    assign slide_c    = slide_big ? 10'd512 : ({4'd0, slide_amt[5:0]} << (3 + {1'b0, sewq}));
    assign slid_up    = vs2 << slide_bits;
    assign slid_dn    = vs2 >> slide_bits;
    assign up_keep    = ~({512{1'b1}} << slide_bits);     // bits below the slide keep vd

    logic [511:0] res [0:3];
    logic [63:0]  msk [0:3];
    logic [63:0]  redsum [0:3];

    genvar s, e;
    generate
        for (s = 0; s < 4; s = s + 1) begin : g_sew
            localparam int W = 8 << s;
            localparam int N = 512 / W;
            for (e = 0; e < N; e = e + 1) begin : g_el
                logic [W-1:0] a, b, r;
                logic         m;
                logic [W-1:0] xt;                          // vzext / vsext: rs1 = 2..7, bit 0 = signed
                if (W > 8) begin : g_x2
                    logic [W-1:0] x2, x4, x8;
                    assign x2 = {{(W/2){iq[15] & vs2[e*(W/2) + W/2 - 1]}}, vs2[e*(W/2) +: W/2]};
                    if (W > 16) assign x4 = {{(W - W/4){iq[15] & vs2[e*(W/4) + W/4 - 1]}}, vs2[e*(W/4) +: W/4]};
                    else        assign x4 = x2;
                    if (W > 32) assign x8 = {{(W - W/8){iq[15] & vs2[e*(W/8) + W/8 - 1]}}, vs2[e*(W/8) +: W/8]};
                    else        assign x8 = x4;
                    assign xt = (iq[17:16] == 2'b11) ? x2 : (iq[17:16] == 2'b10) ? x4 : x8;
                end else begin : g_x1
                    assign xt = vs2[e*W +: W];
                end
                assign a = vs2[e*W +: W];
                assign b = op1[e*W +: W];
                omnibus_vector_element #(.W(W)) u_el (
                    .clk(clk), .latch(step == 3'd2), .f6(f6), .is_mul(is_mul), .is_ext(is_ext), .pick_a(is_merge && !vrf0_mask[e]),
                    .a(a), .b(b), .ext(xt), .up((slid_up[e*W +: W] & ~up_keep[e*W +: W]) | (vd[e*W +: W] & up_keep[e*W +: W])),
                    .dn(slid_dn[e*W +: W]), .gather((b < N) ? vs2[32'(b[$clog2(N)-1:0])*W +: W] : '0), .r(r), .m(m)
                );
                assign res[s][e*W +: W] = r;
                assign msk[s][e]        = m;
            end
            if (N < 64) begin : g_pad
                assign msk[s][63:N] = '0;
            end
            logic [511:0] tree;
            always_comb begin
                // pairs, then pairs of pairs: log2(N) additions deep
                tree = '0; redsum[s] = '0;
                for (int k = 0; k < N; k = k + 1) if (k < vlq) tree[k*W +: W] = vs2[k*W +: W];
                for (int d = 1; d < N; d = d * 2)
                    for (int k = 0; k < N; k = k + 2 * d) tree[k*W +: W] = tree[k*W +: W] + tree[(k + d)*W +: W];
                redsum[s][W-1:0] = tree[W-1:0] + vs1[W-1:0];
            end
        end
    endgenerate

    always_comb begin
        case (sewq)
            2'd0:    scalar_out = {{56{vs2[7]}},  vs2[7:0]};
            2'd1:    scalar_out = {{48{vs2[15]}}, vs2[15:0]};
            2'd2:    scalar_out = {{32{vs2[31]}}, vs2[31:0]};
            default: scalar_out = vs2[63:0];
        endcase
    end

    // result of an ALU operation, and which bits of the destination it covers
    logic [6:0]   act_bytes;
    logic [63:0]  body, elt0;
    always_comb begin
        act_bytes = vlq << sewq;                                  // vlq <= 512/SEW, so at most 64
        for (int k = 0; k < 64; k = k + 1) body[k] = (k < act_bytes);
        case (sewq)
            2'd0:    elt0 = 64'h01;
            2'd1:    elt0 = 64'h03;
            2'd2:    elt0 = 64'h0F;
            default: elt0 = 64'hFF;
        endcase
        wmask = '0;
        wdata = res[sewq];
        if (is_mask) begin
            wdata = {448'd0, msk[sewq]};
            for (int k = 0; k < 64; k = k + 1) wmask[k] = (k < vlq);
        end else if (is_red || is_mv_s_x) begin
            wdata = {448'd0, is_red ? redsum[sewq] : rs1v};
            for (int k = 0; k < 64; k = k + 1) wmask[k*8 +: 8] = {8{elt0[k] && (vlq != 7'd0)}};
        end else begin
            for (int k = 0; k < 64; k = k + 1) wmask[k*8 +: 8] = {8{body[k]}};
        end
    end

    logic [4:0]   g_addr;
    logic         g_we;
    logic [511:0] g_wdata;
    logic [63:0]  g_strb;
    omnibus_vector_bridge u_bridge (
        .vreg_we(guest_vreg_we), .guest_isa_mode(guest_isa), .guest_vreg_idx(guest_vreg_idx),
        .guest_vreg_wdata(guest_vreg_wdata), .guest_vreg_rdata(guest_vreg_rdata),
        .rvv_vreg_addr(g_addr), .rvv_vreg_we(g_we), .rvv_vreg_wdata(g_wdata),
        .rvv_byte_mask(g_strb), .rvv_vreg_rdata(vrf[g_addr])
    );

    logic [511:0] port_d, port_m;
    always_comb begin
        port_d = alu_q; port_m = alu_m;
        if (fp_we) begin port_d = fp_wdata; port_m = fp_wmask; end
        else if (ld_we) begin
            port_d = ld_data;
            for (int k = 0; k < 64; k = k + 1) port_m[k*8 +: 8] = {8{ld_strb[k]}};
        end
    end
    always_ff @(posedge clk) begin
        if ((alu_done && !to_scalar) || ld_we || fp_we) vrf[inst[11:7]] <= (st_data & ~port_m) | (port_d & port_m);
        else if (g_we) begin
            for (int k = 0; k < 64; k = k + 1)
                if (g_strb[k]) vrf[g_addr][k*8 +: 8] <= g_wdata[k*8 +: 8];
        end
    end
endmodule

// One element of a vector integer operation. Combinational but for multiplication, whose partial
// products are held when `latch` is high; r is their sum two steps later.
module omnibus_vector_element #(
    parameter int W = 64
)(
    input  logic         clk,
    input  logic         latch,
    input  logic [5:0]   f6,
    input  logic         is_mul,
    input  logic         is_ext,
    input  logic         pick_a,            // vmerge: the mask bit is 0
    input  logic [W-1:0] a,                 // vs2
    input  logic [W-1:0] b,                 // vs1, scalar or immediate
    input  logic [W-1:0] ext,               // already extended, shifted or gathered elsewhere
    input  logic [W-1:0] up,
    input  logic [W-1:0] dn,
    input  logic [W-1:0] gather,
    output logic [W-1:0] r,
    output logic         m                  // comparison
);
    logic [W-1:0]   p_ll;                   // low half x low half
    logic [W/2-1:0] p_lh, p_hl, p_mid;      // the crossed halves, as far as they count
    always_ff @(posedge clk) p_mid <= p_lh + p_hl;
    always_ff @(posedge clk) if (latch) begin
        p_ll <= W'(a[W/2-1:0]) * W'(b[W/2-1:0]);
        p_lh <= a[W/2-1:0] * b[W-1:W/2];
        p_hl <= a[W-1:W/2] * b[W/2-1:0];
    end
    logic         eq, ltu, lts;
    logic [W:0]   dif;
    logic [W-1:0] sum, rev;
    assign dif = {1'b0, a} - {1'b0, b};
    assign eq  = (a == b);
    assign ltu = dif[W];
    assign lts = (a[W-1] != b[W-1]) ? a[W-1] : dif[W];
    assign sum = (is_mul ? p_ll : a) + (is_mul ? {p_mid, {(W/2){1'b0}}} : b);
    assign rev = b - a;
    always_comb begin
        case (f6[2:0])
            3'd0:    m = eq;
            3'd1:    m = !eq;
            3'd2:    m = ltu;
            3'd3:    m = lts;
            3'd4:    m = ltu || eq;
            3'd5:    m = lts || eq;
            3'd6:    m = !(ltu || eq);
            default: m = !(lts || eq);
        endcase
        r = sum;
        if (is_mul) r = sum;
        else if (is_ext) r = ext;
        else case (f6)
            6'b000010: r = dif[W-1:0];
            6'b000011: r = rev;
            6'b000100: r = ltu ? a : b;
            6'b000101: r = lts ? a : b;
            6'b000110: r = ltu ? b : a;
            6'b000111: r = lts ? b : a;
            6'b001001: r = a & b;
            6'b001010: r = a | b;
            6'b001011: r = a ^ b;
            6'b010111: r = pick_a ? a : b;
            6'b100101: r = a << b[$clog2(W)-1:0];
            6'b101000: r = a >> b[$clog2(W)-1:0];
            6'b101001: r = $signed(a) >>> b[$clog2(W)-1:0];
            6'b001110: r = up;
            6'b001111: r = dn;
            6'b001100: r = gather;
            default:   r = sum;
        endcase
    end
endmodule
