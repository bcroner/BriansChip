// 32 x 512-bit vector register file and the RVV subset the binary translator emits
// (LMUL = 1, unmasked, SEW 8/16/32/64, inactive and tail elements left undisturbed).
// Floating-point element operations are computed outside, in the hart's FPU, and written through fp_*.
// The guest port maps x86 YMM / ARM Q registers onto the file through omnibus_vector_bridge.
module omnibus_vector_unit (
    input  logic         clk,
    input  logic         rst_n,

    // vector ALU operation, committed when alu_we is high
    input  logic         alu_we,
    input  logic [31:0]  inst,
    input  logic [63:0]  rs1v,
    input  logic [1:0]   sew,            // 0..3 = 8..64 bits
    input  logic [6:0]   vl,
    output logic [63:0]  scalar_out,     // vmv.x.s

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
    assign f6      = inst[31:26];
    assign f3      = inst[14:12];
    assign vs2     = vrf[inst[24:20]];
    assign vs1     = vrf[inst[19:15]];
    assign vd      = vrf[inst[11:7]];
    assign st_data = vd;
    assign vs1_data = vs1;
    assign vs2_data = vs2;

    logic [63:0] simm, sc;
    logic        is_vv, is_mv_s_x, is_red, is_mask, is_mul, is_merge, is_ext;
    assign simm      = {{59{inst[19]}}, inst[19:15]};
    logic        is_shift;                                  // shift amounts are unsigned immediates
    assign is_shift  = (f6 == 6'b100101) || (f6 == 6'b101000) || (f6 == 6'b101001);
    assign sc        = (f3 != 3'b011) ? rs1v : is_shift ? {59'd0, inst[19:15]} : simm;
    assign is_vv     = (f3 == 3'b000) || (f3 == 3'b010);
    assign is_mv_s_x = (f3[2] && f3[1:0] != 2'b00) && (f6 == 6'b010000);     // vmv.s.x, vfmv.s.f
    assign is_red    = (f3 == 3'b010) && (f6 == 6'b000000);
    assign is_mul    = (f3[1:0] == 2'b10) && (f6 == 6'b100101);
    assign is_mask   = (f3[1:0] != 2'b10) && (f6[5:3] == 3'b011);
    assign is_ext    = (f3 == 3'b010) && (f6 == 6'b010010);
    assign is_merge  = (f6 == 6'b010111) && !inst[25];

    // broadcast the scalar / immediate operand
    always_comb begin
        case (sew)
            2'd0:    op1 = {64{sc[7:0]}};
            2'd1:    op1 = {32{sc[15:0]}};
            2'd2:    op1 = {16{sc[31:0]}};
            default: op1 = {8{sc}};
        endcase
        if (is_vv) op1 = vs1;
    end

    // slides: the amount is unsigned (rs1 or uimm5)
    logic [63:0]  slide_amt;
    logic [9:0]   slide_bits;
    logic         slide_big;
    logic [511:0] slid_up, slid_dn, up_keep;
    assign slide_amt  = (f3 == 3'b011) ? {59'd0, inst[19:15]} : rs1v;
    assign slide_big  = (slide_amt >= (64'd64 >> sew));
    assign slide_bits = slide_big ? 10'd512 : ({4'd0, slide_amt[5:0]} << (3 + {1'b0, sew}));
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
                    assign x2 = {{(W/2){inst[15] & vs2[e*(W/2) + W/2 - 1]}}, vs2[e*(W/2) +: W/2]};
                    if (W > 16) assign x4 = {{(W - W/4){inst[15] & vs2[e*(W/4) + W/4 - 1]}}, vs2[e*(W/4) +: W/4]};
                    else        assign x4 = x2;
                    if (W > 32) assign x8 = {{(W - W/8){inst[15] & vs2[e*(W/8) + W/8 - 1]}}, vs2[e*(W/8) +: W/8]};
                    else        assign x8 = x4;
                    assign xt = (inst[17:16] == 2'b11) ? x2 : (inst[17:16] == 2'b10) ? x4 : x8;
                end else begin : g_x1
                    assign xt = vs2[e*W +: W];
                end
                assign a = vs2[e*W +: W];
                assign b = op1[e*W +: W];
                always_comb begin
                    case (f6[2:0])
                        3'd0:    m = (a == b);
                        3'd1:    m = (a != b);
                        3'd2:    m = (a < b);
                        3'd3:    m = ($signed(a) < $signed(b));
                        3'd4:    m = (a <= b);
                        3'd5:    m = ($signed(a) <= $signed(b));
                        3'd6:    m = (a > b);
                        default: m = ($signed(a) > $signed(b));
                    endcase
                    r = a + b;
                    if (is_mul) r = a * b;
                    else if (is_ext) r = xt;
                    else case (f6)
                        6'b000010: r = a - b;
                        6'b000011: r = b - a;
                        6'b000100: r = (a < b) ? a : b;
                        6'b000101: r = ($signed(a) < $signed(b)) ? a : b;
                        6'b000110: r = (a < b) ? b : a;
                        6'b000111: r = ($signed(a) < $signed(b)) ? b : a;
                        6'b001001: r = a & b;
                        6'b001010: r = a | b;
                        6'b001011: r = a ^ b;
                        6'b010111: r = (is_merge && !vrf0_mask[e]) ? a : b;
                        6'b100101: r = a << b[$clog2(W)-1:0];
                        6'b101000: r = a >> b[$clog2(W)-1:0];
                        6'b101001: r = $signed(a) >>> b[$clog2(W)-1:0];
                        6'b001110: r = (slid_up[e*W +: W] & ~up_keep[e*W +: W]) | (vd[e*W +: W] & up_keep[e*W +: W]);
                        6'b001111: r = slid_dn[e*W +: W];
                        6'b001100: r = (b < N) ? vs2[32'(b[$clog2(N)-1:0])*W +: W] : '0;   // vrgather.vv
                        default:   r = a + b;
                    endcase
                end
                assign res[s][e*W +: W] = r;
                assign msk[s][e]        = m;
            end
            if (N < 64) begin : g_pad
                assign msk[s][63:N] = '0;
            end
            always_comb begin
                redsum[s] = {{(64-W+1){1'b0}}, vs1[W-2:0]};
                redsum[s][W-1] = vs1[W-1];
                for (int k = 0; k < N; k = k + 1)
                    if (k < vl) redsum[s][W-1:0] = redsum[s][W-1:0] + vs2[k*W +: W];
            end
        end
    endgenerate

    logic [63:0] vrf0_mask;
    assign vrf0_mask = vrf[0][63:0];

    always_comb begin
        case (sew)
            2'd0:    scalar_out = {{56{vs2[7]}},  vs2[7:0]};
            2'd1:    scalar_out = {{48{vs2[15]}}, vs2[15:0]};
            2'd2:    scalar_out = {{32{vs2[31]}}, vs2[31:0]};
            default: scalar_out = vs2[63:0];
        endcase
    end

    // write port
    logic [511:0] wdata;
    logic [511:0] wmask;
    logic [6:0]   act_bytes;
    logic [63:0]  body, elt0;
    always_comb begin
        act_bytes = vl << sew;                                  // vl <= 512/SEW, so at most 64
        for (int k = 0; k < 64; k = k + 1) body[k] = (k < act_bytes);
        case (sew)
            2'd0:    elt0 = 64'h01;
            2'd1:    elt0 = 64'h03;
            2'd2:    elt0 = 64'h0F;
            default: elt0 = 64'hFF;
        endcase
        wmask = '0;
        wdata = res[sew];
        if (fp_we) begin
            wdata = fp_wdata;
            wmask = fp_wmask;
        end else if (ld_we) begin
            wdata = ld_data;
            for (int k = 0; k < 64; k = k + 1) wmask[k*8 +: 8] = {8{ld_strb[k]}};
        end else if (is_mask) begin
            wdata = {448'd0, msk[sew]};
            for (int k = 0; k < 64; k = k + 1) wmask[k] = (k < vl);
        end else if (is_red || is_mv_s_x) begin
            wdata = {448'd0, is_red ? redsum[sew] : rs1v};
            for (int k = 0; k < 64; k = k + 1) wmask[k*8 +: 8] = {8{elt0[k] && (vl != 7'd0)}};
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

    always_ff @(posedge clk) begin
        if (alu_we || ld_we || fp_we) vrf[inst[11:7]] <= (vd & ~wmask) | (wdata & wmask);
        else if (g_we) begin
            for (int k = 0; k < 64; k = k + 1)
                if (g_strb[k]) vrf[g_addr][k*8 +: 8] <= g_wdata[k*8 +: 8];
        end
    end
    logic unused;
    assign unused = rst_n;
endmodule
