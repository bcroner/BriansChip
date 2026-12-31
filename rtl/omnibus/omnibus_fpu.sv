// IEEE 754 single and double floating-point unit for RV64F, RV64D and the vector elements.
//
// The arithmetic comes from BriansRISCV (rtl/backend/fpu.sv, commit 91030e2), split here into an
// operand register and a pipeline of seven registered stages that accepts one operation per cycle:
//
//   E1  unpack, normalize subnormals          E5  count leading zeros, normalize
//   E2  multiply; special cases, compares     E6  shift results below the normal range
//   E3  compare exponents, align              E7  round, pack, flags
//   E4  add or subtract
//
// With early_i set, a compare, classify, move or conversion to an integer register leaves on the
// separate early port instead, three or five cycles after it went in.
//
// FDIV and FSQRT leave the pipeline at E2 for a 64-step iterative unit and come back at E6.
// `ready_o` stays low from the time one is accepted until its result is out, so results always
// leave in the order the operations went in.
//
// Arithmetic is exact before a single rounding step: additions align in a 257-bit window with a
// sticky bit for anything shifted further, products are kept whole (106 bits), FMA adds the exact
// product to the exact addend. All five rounding modes, the five flags and subnormals are
// implemented; tininess is detected after rounding, as RISC-V specifies. NaN results are the
// canonical NaN; single results are NaN-boxed, and a single operand that is not properly boxed
// reads as the canonical NaN.
//
// op_i is the instruction word (OP-FP or one of the four FMA opcodes); rm_i is the resolved
// rounding mode (0-4). tag_i comes back with the result.
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off WIDTHTRUNC */
module omnibus_fpu #(
    parameter int TAGW = 7
)(
    input  logic            clk,
    input  logic            rst_n,

    input  logic            valid_i,
    output logic            ready_o,
    input  logic            early_i,
    input  logic [TAGW-1:0] tag_i,
    input  logic [31:0]     op_i,
    input  logic [2:0]      rm_i,
    input  logic [63:0]     a_i,         // fs1
    input  logic [63:0]     b_i,         // fs2
    input  logic [63:0]     c_i,         // fs3 (FMA)
    input  logic [63:0]     x_i,         // integer rs1 (FCVT.fmt.int, FMV.fmt.X)

    output logic            valid_o,
    output logic [TAGW-1:0] tag_o,
    output logic [63:0]     result_o,
    output logic [4:0]      flags_o,     // NV DZ OF UF NX

    output logic            early_valid_o,
    output logic [63:0]     early_result_o,
    output logic [4:0]      early_flags_o,

    output logic            busy_o       // anything accepted and not yet out
);
    localparam logic [63:0] BOX    = 64'hFFFF_FFFF_0000_0000;
    localparam logic [63:0] QNAN_S = 64'hFFFF_FFFF_7FC0_0000;
    localparam logic [63:0] QNAN_D = 64'h7FF8_0000_0000_0000;
    localparam logic [2:0]  RNE = 3'd0, RTZ = 3'd1, RDN = 3'd2, RUP = 3'd3, RMM = 3'd4;

    typedef struct packed {
        logic               s;
        logic signed [15:0] e;      // value = 1.m * 2^e (m[52] is the leading 1)
        logic [52:0]        m;
        logic               zero, inf, nan, snan;
    } unp_t;

    // ---------------- helpers ----------------
    function automatic logic [63:0] unbox(input logic [63:0] v);
        return (v[63:32] == 32'hFFFF_FFFF) ? v : QNAN_S;
    endfunction

    function automatic unp_t unpack(input logic d, input logic [63:0] raw);
        unp_t        u;
        logic [10:0] ex;
        logic [52:0] mm;
        int          sh;
        u = '0;
        if (d) begin
            u.s = raw[63]; ex = raw[62:52]; mm = {1'b0, raw[51:0]};
            if (ex == 11'h7FF) begin
                u.inf = (raw[51:0] == '0); u.nan = !u.inf; u.snan = u.nan && !raw[51];
            end else if (ex == '0) begin
                if (raw[51:0] == '0) u.zero = 1'b1;
                else begin
                    sh = 0;
                    for (int i = 52; i >= 0; i--) if (mm[i] == 1'b0 && sh == 52 - i) sh = sh + 1;
                    u.m = mm << sh;
                    u.e = 16'(-1022 - sh);
                end
            end else begin
                u.m = {1'b1, raw[51:0]};
                u.e = 16'($signed({5'd0, ex}) - 16'sd1023);
            end
        end else begin
            logic [63:0] v;
            v = unbox(raw);
            u.s = v[31]; ex = {3'd0, v[30:23]}; mm = {1'b0, v[22:0], 29'd0};
            if (v[30:23] == 8'hFF) begin
                u.inf = (v[22:0] == '0); u.nan = !u.inf; u.snan = u.nan && !v[22];
            end else if (v[30:23] == '0) begin
                if (v[22:0] == '0) u.zero = 1'b1;
                else begin
                    sh = 0;
                    for (int i = 52; i >= 0; i--) if (mm[i] == 1'b0 && sh == 52 - i) sh = sh + 1;
                    u.m = mm << sh;
                    u.e = 16'(-126 - sh);
                end
            end else begin
                u.m = {1'b1, v[22:0], 29'd0};
                u.e = 16'($signed({8'd0, v[30:23]}) - 16'sd127);
            end
        end
        return u;
    endfunction

    function automatic logic rnd_up(input logic [2:0] rm, input logic s, input logic lsb,
                                    input logic g, input logic rest);
        case (rm)
            RNE:     return g && (rest || lsb);
            RTZ:     return 1'b0;
            RDN:     return s && (g || rest);
            RUP:     return !s && (g || rest);
            default: return g;                                   // RMM
        endcase
    endfunction

    function automatic logic [63:0] mk_inf(input logic d, input logic s);
        return d ? {s, 11'h7FF, 52'd0} : BOX | {32'd0, s, 8'hFF, 23'd0};
    endfunction
    function automatic logic [63:0] mk_zero(input logic d, input logic s);
        return d ? {s, 63'd0} : BOX | {32'd0, s, 31'd0};
    endfunction

    // ================================================================ input register -> E1
    logic            v1, ea1;
    logic [TAGW-1:0] tag1;
    logic [31:0]     op1;
    logic [2:0]      rm1;
    logic [63:0]     a1, b1, c1, x1;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v1 <= 1'b0;
        else        v1 <= valid_i && ready_o;
    end
    always_ff @(posedge clk) if (valid_i && ready_o) begin
        tag1 <= tag_i; ea1 <= early_i; op1 <= op_i; rm1 <= rm_i; a1 <= a_i; b1 <= b_i; c1 <= c_i; x1 <= x_i;
    end

    // ================================================================ E1: unpack
    logic            v2, ea2;
    logic [TAGW-1:0] tag2;
    logic [31:0]     op2;
    logic [2:0]      rm2;
    logic [63:0]     a2, b2, x2;
    unp_t            ua, ub, uc, us;
    logic            ineg2;
    logic [63:0]     imag2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v2 <= 1'b0;
        else        v2 <= v1;
    end
    always_ff @(posedge clk) if (v1) begin
        logic [63:0] v;
        tag2 <= tag1; ea2 <= ea1; op2 <= op1; rm2 <= rm1; a2 <= a1; b2 <= b1; x2 <= x1;
        ua <= unpack(op1[25], a1);
        ub <= unpack(op1[25], b1);
        uc <= unpack(op1[25], c1);
        us <= unpack(!op1[25], a1);                      // FCVT.S.D, FCVT.D.S: source is the other format
        case (op1[21:20])
            2'd0:    v = {{32{x1[31]}}, x1[31:0]};
            2'd1:    v = {32'd0, x1[31:0]};
            default: v = x1;
        endcase
        ineg2 <= !op1[20] && v[63];
        imag2 <= (!op1[20] && v[63]) ? -v : v;
    end

    // ================================================================ E2: multiply, specials, simple operations
    wire [6:0] opc2  = op2[6:0];
    wire [4:0] f5    = op2[31:27];
    wire       dbl   = op2[25];
    wire [2:0] f3    = op2[14:12];
    wire       is_fma = opc2 inside {7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111};
    wire       is_div = !is_fma && (f5 == 5'b00011);
    wire       is_sqrt = !is_fma && (f5 == 5'b01011);
    wire       is_toint = !is_fma && (f5 == 5'b11000);

    logic               byp, ps, cs;             // byp: res/fl is already the answer
    logic [63:0]        res;
    logic [4:0]         fl;
    logic [127:0]       pm, cm;                  // value = M * 2^(E - 127)
    logic signed [15:0] pe, ce;
    logic [105:0]       pr;
    assign pr = 106'(ua.m) * 106'(ub.m);

    always_comb begin
        logic [63:0] qn;
        byp = 1'b1; res = 64'd0; fl = 5'd0;
        ps = ua.s; pe = ua.e; pm = ua.zero ? 128'd0 : {ua.m, 75'd0};
        cs = ub.s; ce = ub.e; cm = 128'd0;
        qn = dbl ? QNAN_D : QNAN_S;
        if (is_fma) begin
            ps = ua.s ^ ub.s ^ ((opc2 == 7'b1001011) || (opc2 == 7'b1001111));     // FNMSUB, FNMADD
            cs = uc.s ^ ((opc2 == 7'b1000111) || (opc2 == 7'b1001111));            // FMSUB, FNMADD
            pm = (ua.zero || ub.zero) ? 128'd0 : {pr, 22'd0};
            pe = (ua.zero || ub.zero) ? 16'sd0 : ua.e + ub.e + 16'sd1;
            cm = uc.zero ? 128'd0 : {uc.m, 75'd0};
            ce = uc.e;
            if (ua.nan || ub.nan || uc.nan) begin
                res = qn; fl = {ua.snan || ub.snan || uc.snan || (ua.inf && ub.zero) || (ua.zero && ub.inf), 4'd0};
            end else if ((ua.inf && ub.zero) || (ua.zero && ub.inf) || ((ua.inf || ub.inf) && uc.inf && ps != cs)) begin
                res = qn; fl = 5'b10000;
            end else if (ua.inf || ub.inf) res = mk_inf(dbl, ps);
            else if (uc.inf) res = mk_inf(dbl, cs);
            else if ((ua.zero || ub.zero) && uc.zero) res = mk_zero(dbl, (ps == cs) ? ps : (rm2 == RDN));
            else byp = 1'b0;
        end else case (f5)
            5'b00000, 5'b00001: begin                    // FADD, FSUB
                cs = ub.s ^ f5[0];
                cm = ub.zero ? 128'd0 : {ub.m, 75'd0};
                if (ua.nan || ub.nan) begin res = qn; fl = {ua.snan || ub.snan, 4'd0}; end
                else if (ua.inf && ub.inf && ua.s != cs) begin res = qn; fl = 5'b10000; end
                else if (ua.inf || ub.inf) res = mk_inf(dbl, ua.inf ? ua.s : cs);
                else if (ua.zero && ub.zero) res = mk_zero(dbl, (ua.s == cs) ? ua.s : (rm2 == RDN));
                else byp = 1'b0;
            end
            5'b00010: begin                              // FMUL
                ps = ua.s ^ ub.s; pm = {pr, 22'd0}; pe = ua.e + ub.e + 16'sd1; cs = ps;
                if (ua.nan || ub.nan) begin res = qn; fl = {ua.snan || ub.snan, 4'd0}; end
                else if ((ua.inf && ub.zero) || (ua.zero && ub.inf)) begin res = qn; fl = 5'b10000; end
                else if (ua.inf || ub.inf) res = mk_inf(dbl, ps);
                else if (ua.zero || ub.zero) res = mk_zero(dbl, ps);
                else byp = 1'b0;
            end
            5'b00011: begin                              // FDIV: special cases; the rest iterates
                ps = ua.s ^ ub.s;
                if (ua.nan || ub.nan) begin res = qn; fl = {ua.snan || ub.snan, 4'd0}; end
                else if ((ua.inf && ub.inf) || (ua.zero && ub.zero)) begin res = qn; fl = 5'b10000; end
                else if (ua.inf || ub.zero) begin res = mk_inf(dbl, ps); fl = {1'b0, ub.zero && !ua.inf, 3'd0}; end
                else if (ua.zero || ub.inf) res = mk_zero(dbl, ps);
                else byp = 1'b0;
            end
            5'b01011: begin                              // FSQRT: special cases; the rest iterates
                if (ua.nan) begin res = qn; fl = {ua.snan, 4'd0}; end
                else if (ua.zero) res = mk_zero(dbl, ua.s);
                else if (ua.s) begin res = qn; fl = 5'b10000; end
                else if (ua.inf) res = mk_inf(dbl, 1'b0);
                else byp = 1'b0;
            end
            5'b00100: begin                              // FSGNJ, FSGNJN, FSGNJX
                logic [63:0] x, y;
                logic        sb;
                x = dbl ? a2 : unbox(a2);
                y = dbl ? b2 : unbox(b2);
                if (dbl) begin
                    sb = (f3 == 3'd0) ? y[63] : (f3 == 3'd1) ? !y[63] : (x[63] ^ y[63]);
                    res = {sb, x[62:0]};
                end else begin
                    sb = (f3 == 3'd0) ? y[31] : (f3 == 3'd1) ? !y[31] : (x[31] ^ y[31]);
                    res = BOX | {32'd0, sb, x[30:0]};
                end
            end
            5'b00101, 5'b10100: begin                    // FMIN, FMAX; FLE, FLT, FEQ
                logic        lt, eq, bz;
                logic [63:0] x, y;
                x  = dbl ? a2 : unbox(a2);
                y  = dbl ? b2 : unbox(b2);
                bz = ua.zero && ub.zero;
                eq = bz || (dbl ? x == y : x[31:0] == y[31:0]);
                if (bz) lt = !f5[4] && ua.s && !ub.s;    // -0 < +0 only for FMIN, FMAX
                else if (ua.s != ub.s) lt = ua.s;
                else lt = ua.s ? (dbl ? x[62:0] > y[62:0] : x[30:0] > y[30:0])
                               : (dbl ? x[62:0] < y[62:0] : x[30:0] < y[30:0]);
                if (!f5[4]) begin
                    fl = {ua.snan || ub.snan, 4'd0};
                    if (ua.nan && ub.nan) res = qn;
                    else if (ua.nan)      res = y;
                    else if (ub.nan)      res = x;
                    else                  res = (lt != (f3 == 3'd1)) ? x : y;
                    if (!dbl) res = res | BOX;
                end else if (ua.nan || ub.nan) fl = {(f3 == 3'd2) ? (ua.snan || ub.snan) : 1'b1, 4'd0};
                else res = {63'd0, (f3 == 3'd2) ? eq : (f3 == 3'd1) ? lt : (lt || eq)};
            end
            5'b01000: begin                              // FCVT.S.D, FCVT.D.S
                ps = us.s; pe = us.e; pm = {us.m, 75'd0}; cs = ps;
                if (us.nan) begin res = qn; fl = {us.snan, 4'd0}; end
                else if (us.inf) res = mk_inf(dbl, us.s);
                else if (us.zero) res = mk_zero(dbl, us.s);
                else byp = 1'b0;
            end
            5'b11000: byp = 1'b0;                        // FCVT.int.fmt: finished in E3 and E4
            5'b11010: begin                              // FCVT.fmt.int
                ps = ineg2; pe = 16'sd63; pm = {imag2, 64'd0}; cs = ps;
                if (imag2 == 64'd0) res = mk_zero(dbl, 1'b0); else byp = 1'b0;
            end
            5'b11100: begin                              // FMV.X.fmt, FCLASS
                if (f3 == 3'd0) res = dbl ? a2 : {{32{a2[31]}}, a2[31:0]};
                else begin
                    logic [9:0]  cl;
                    logic        sub;
                    logic [63:0] v;
                    v   = unbox(a2);
                    sub = dbl ? (a2[62:52] == 11'd0 && a2[51:0] != 52'd0) : (v[30:23] == 8'd0 && v[22:0] != 23'd0);
                    cl  = 10'd0;
                    if (ua.inf)       cl[ua.s ? 0 : 7] = 1'b1;
                    else if (ua.nan)  cl[ua.snan ? 8 : 9] = 1'b1;
                    else if (ua.zero) cl[ua.s ? 3 : 4] = 1'b1;
                    else if (sub)     cl[ua.s ? 2 : 5] = 1'b1;
                    else              cl[ua.s ? 1 : 6] = 1'b1;
                    res = {54'd0, cl};
                end
            end
            default: res = dbl ? x2 : BOX | {32'd0, x2[31:0]};                     // FMV.fmt.X
        endcase
    end

    logic               v3, ea3, byp3, int3, d3, ps3, cs3;
    logic [TAGW-1:0]    tag3;
    logic [2:0]         rm3;
    logic [1:0]         ity3;
    logic [63:0]        res3;
    logic [4:0]         fl3;
    logic [127:0]       pm3, cm3;
    logic signed [15:0] pe3, ce3;
    unp_t               ua3;
    logic               iter_start;
    assign iter_start = v2 && (is_div || is_sqrt) && !byp;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v3 <= 1'b0;
        else        v3 <= v2 && !iter_start;
    end
    always_ff @(posedge clk) if (v2) begin
        ea3 <= ea2; byp3 <= byp; int3 <= is_toint; d3 <= dbl; ps3 <= ps; cs3 <= cs; tag3 <= tag2; rm3 <= rm2; ity3 <= op2[21:20];
        res3 <= res; fl3 <= fl; pm3 <= pm; cm3 <= cm; pe3 <= pe; ce3 <= ce; ua3 <= ua;
    end

    // ================================================================ E3: align
    logic               v4, ea4, byp4, int4, d4, sa4, sb4;
    logic [TAGW-1:0]    tag4;
    logic [2:0]         rm4;
    logic [1:0]         ity4;
    logic [63:0]        res4;
    logic [4:0]         fl4;
    logic [127:0]       A4;
    logic [256:0]       B4;
    logic signed [15:0] e4;
    logic [63:0]        I4;                              // FCVT.int: integer part, guard, sticky
    logic               g4, st4, big4;
    unp_t               ua4;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v4 <= 1'b0;
        else        v4 <= v3 && !(ea3 && byp3);
    end
    always_ff @(posedge clk) if (v3) begin
        logic               swp;
        logic signed [15:0] e1, e2;
        logic [127:0]       m2;
        logic [256:0]       full;
        logic [127:0]       X;
        int                 dd, sh;
        ea4 <= ea3; byp4 <= byp3; int4 <= int3; d4 <= d3; tag4 <= tag3; rm4 <= rm3; ity4 <= ity3; res4 <= res3; fl4 <= fl3; ua4 <= ua3;
        swp = (cm3 != 128'd0) && (pm3 == 128'd0 || ce3 > pe3);
        A4  <= swp ? cm3 : pm3;
        e1  = swp ? ce3 : pe3;
        m2  = swp ? pm3 : cm3;
        e2  = swp ? pe3 : ce3;
        e4  <= e1;
        sa4 <= swp ? cs3 : ps3;
        sb4 <= swp ? ps3 : cs3;
        full = {1'b0, m2, 128'd0};
        dd   = (m2 == 128'd0) ? 0 : int'(e1) - int'(e2);
        if (dd >= 256) B4 <= {256'd0, 1'b1};
        else begin
            B4    <= full >> dd;
            B4[0] <= ((full >> dd) & 257'd1) != 257'd0 || ((full & ((257'd1 << dd) - 257'd1)) != 257'd0);
        end
        // FCVT.int
        sh   = int'(ua3.e) + 12;
        X    = (sh >= 0 && sh < 76) ? {75'd0, ua3.m} << sh : 128'd0;
        big4 <= !ua3.zero && int'(ua3.e) >= 64;
        I4   <= X[127:64];
        g4   <= X[63];
        st4  <= (X[62:0] != 63'd0) || (sh < 0 && !ua3.zero);
    end

    // ================================================================ E4: add; finish FCVT.int
    logic               v5, ea5, byp5, d5, s5;
    logic [TAGW-1:0]    tag5;
    logic [2:0]         rm5;
    logic [63:0]        res5;
    logic [4:0]         fl5;
    logic [256:0]       S5;
    logic signed [15:0] e5;
    logic [63:0]        ires;
    logic [4:0]         ifl;
    always_comb begin
        logic [64:0] I;
        logic        nv, wide, uns, pos, up;
        wide = ity4[1]; uns = ity4[0];
        up   = rnd_up(rm4, ua4.s, I4[0], g4, st4);
        I    = {1'b0, I4} + 65'(up);
        if (ua4.nan || ua4.inf || big4) nv = 1'b1;
        else if (uns) nv = (ua4.s && I != 65'd0) || (!ua4.s && (wide ? I[64] : I > 65'h0_FFFF_FFFF));
        else nv = ua4.s ? (wide ? I > 65'h0_8000_0000_0000_0000 : I > 65'h0_8000_0000)
                        : (wide ? I > 65'h0_7FFF_FFFF_FFFF_FFFF : I > 65'h0_7FFF_FFFF);
        pos = ua4.nan || !ua4.s;
        if (nv) begin
            if (uns) ires = pos ? 64'hFFFF_FFFF_FFFF_FFFF : 64'd0;
            else     ires = pos ? (wide ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF)
                                : (wide ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000);
            ifl = 5'b10000;
        end else begin
            ires = ua4.s ? -I[63:0] : I[63:0];
            if (!wide) ires = {{32{ires[31]}}, ires[31:0]};
            ifl = {4'd0, g4 || st4};
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v5 <= 1'b0;
        else        v5 <= v4;
    end
    always_ff @(posedge clk) if (v4) begin
        logic [256:0] A;
        A = {1'b0, A4, 128'd0};
        ea5 <= ea4; byp5 <= byp4 || int4; d5 <= d4; tag5 <= tag4; rm5 <= rm4; e5 <= e4;
        res5 <= int4 ? ires : res4; fl5 <= int4 ? ifl : fl4;
        if (sa4 == sb4)   begin S5 <= A + B4; s5 <= sa4; end
        else if (A >= B4) begin S5 <= A - B4; s5 <= sa4; end
        else              begin S5 <= B4 - A; s5 <= sb4; end
    end

    // ================================================================ E5: normalize
    logic               v6, byp6, d6, s6, st6;
    logic [TAGW-1:0]    tag6;
    logic [2:0]         rm6;
    logic [63:0]        res6, m6;
    logic [4:0]         fl6;
    logic signed [15:0] e6;

    logic               it_done, it_s, it_d, it_st;      // from the iterative unit
    logic [TAGW-1:0]    it_tag;
    logic [2:0]         it_rm;
    logic [63:0]        it_m;
    logic signed [15:0] it_e;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v6 <= 1'b0;
        else        v6 <= (v5 && !ea5) || it_done;
    end
    always_ff @(posedge clk) begin
        if (it_done) begin
            byp6 <= 1'b0; d6 <= it_d; s6 <= it_s; st6 <= it_st; tag6 <= it_tag; rm6 <= it_rm; m6 <= it_m; e6 <= it_e; fl6 <= 5'd0; res6 <= 64'd0;
        end else if (v5) begin
            int           lz;
            logic [256:0] T;
            lz = 0;
            for (int i = 256; i >= 0; i--) if (S5[i] == 1'b0 && lz == 256 - i) lz = lz + 1;
            T   = S5 << lz;
            m6  <= T[256:193];
            st6 <= (T[192:0] != 193'd0);
            e6  <= 16'(int'(e5) + 1 - lz);
            s6  <= s5; d6 <= d5; tag6 <= tag5; rm6 <= rm5; fl6 <= fl5;
            byp6 <= byp5 || (S5 == 257'd0);
            res6 <= byp5 ? res5 : mk_zero(d5, rm5 == RDN);     // exact cancellation
        end
    end

    // ================================================================ E6: bring values below the normal range to the fixed exponent
    logic               v7, byp7, d7, s7, st7, tiny7;
    logic [TAGW-1:0]    tag7;
    logic [2:0]         rm7;
    logic [63:0]        res7, m7;
    logic [4:0]         fl7;
    logic signed [15:0] e7;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) v7 <= 1'b0;
        else        v7 <= v6;
    end
    always_ff @(posedge clk) if (v6) begin
        int          p, emin, dsh;
        logic [53:0] mu;
        logic [63:0] rmask;
        logic        carry_u;
        byp7 <= byp6; d7 <= d6; s7 <= s6; tag7 <= tag6; rm7 <= rm6; res7 <= res6; fl7 <= fl6;
        p    = d6 ? 53 : 24;
        emin = d6 ? -1022 : -126;
        // tininess after rounding: would the value, rounded to p bits with an unbounded
        // exponent, still be below 2^emin?
        mu      = 54'(m6 >> (64 - p));
        rmask   = (64'd1 << (63 - p)) - 64'd1;
        carry_u = rnd_up(rm6, s6, mu[0], m6[63 - p], ((m6 & rmask) != 64'd0) || st6) && (mu == ((54'd1 << p) - 54'd1));
        tiny7   <= (int'(e6) < emin - 1) || (int'(e6) == emin - 1 && !carry_u);
        dsh     = emin - int'(e6);
        if (dsh <= 0) begin m7 <= m6; st7 <= st6; e7 <= e6; end
        else begin
            e7 <= 16'(emin);
            if (dsh >= 64) begin m7 <= 64'd0; st7 <= 1'b1; end
            else begin m7 <= m6 >> dsh; st7 <= st6 || ((m6 & ((64'd1 << dsh) - 64'd1)) != 64'd0); end
        end
    end

    // ================================================================ E7: round and pack
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) valid_o <= 1'b0;
        else        valid_o <= v7;
    end
    always_ff @(posedge clk) if (v7) begin
        int                 p, emax, bias;
        logic [53:0]        mant, mr;
        logic [63:0]        rmask;
        logic               g, rest, of, to_inf;
        logic signed [15:0] ee;
        logic [10:0]        bexp;
        tag_o <= tag7;
        p    = d7 ? 53 : 24;
        emax = d7 ? 1023 : 127;
        bias = emax;
        mant  = 54'(m7 >> (64 - p));
        g     = m7[63 - p];
        rmask = (64'd1 << (63 - p)) - 64'd1;
        rest  = ((m7 & rmask) != 64'd0) || st7;
        mr    = mant + 54'(rnd_up(rm7, s7, mant[0], g, rest));
        ee    = e7;
        if (mr[p]) begin mr = mr >> 1; ee = ee + 16'sd1; end
        of     = int'(ee) > emax;
        to_inf = (rm7 == RNE) || (rm7 == RMM) || (rm7 == RUP && !s7) || (rm7 == RDN && s7);
        bexp   = mr[p - 1] ? 11'(int'(ee) + bias) : 11'd0;
        if (byp7) begin result_o <= res7; flags_o <= fl7; end
        else begin
            flags_o <= {2'b00, of, tiny7 && (g || rest), g || rest || of};
            if (of)      result_o <= to_inf ? mk_inf(d7, s7) : d7 ? {s7, 11'h7FE, {52{1'b1}}} : BOX | {32'd0, s7, 8'hFE, {23{1'b1}}};
            else if (d7) result_o <= {s7, bexp, mr[51:0]};
            else         result_o <= BOX | {32'd0, s7, bexp[7:0], mr[22:0]};
        end
    end

    // ================================================================ divide and square root, one bit per cycle
    typedef enum logic [1:0] { I_IDLE, I_RUN, I_DONE } istate_e;
    istate_e            ist;
    logic [6:0]         icnt;
    logic               i_sqrt;
    logic signed [15:0] i_e;
    logic [54:0]        dv_r, dv_b;        // division remainder, divisor
    logic [64:0]        dv_q;
    logic [127:0]       sq_rad;            // square root radicand
    logic [66:0]        sq_rem;
    logic [63:0]        sq_root;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ist <= I_IDLE; icnt <= 7'd0; i_sqrt <= 1'b0; i_e <= 16'sd0; it_s <= 1'b0; it_d <= 1'b0; it_rm <= 3'd0; it_tag <= '0;
            dv_r <= '0; dv_b <= '0; dv_q <= '0; sq_rad <= '0; sq_rem <= '0; sq_root <= '0;
        end else case (ist)
            I_IDLE: if (iter_start) begin
                i_sqrt <= is_sqrt; it_d <= dbl; it_rm <= rm2; it_tag <= tag2; icnt <= 7'd64; ist <= I_RUN;
                if (is_sqrt) begin
                    logic signed [15:0] ev;
                    ev      = ua.e[0] ? ua.e - 16'sd1 : ua.e;
                    sq_rad  <= {ua.e[0] ? {ua.m, 1'b0} : {1'b0, ua.m}, 74'd0};
                    sq_rem  <= '0; sq_root <= '0; it_s <= 1'b0; i_e <= ev >>> 1;
                end else begin
                    logic q64;
                    q64  = (ua.m >= ub.m);
                    dv_r <= q64 ? {2'b00, ua.m} - {2'b00, ub.m} : {2'b00, ua.m};
                    dv_b <= {2'b00, ub.m};
                    dv_q <= {q64, 64'd0};
                    it_s <= ps; i_e <= ua.e - ub.e;
                end
            end
            I_RUN: begin
                if (i_sqrt) begin
                    logic [66:0] rem, trial;
                    rem   = {sq_rem[64:0], sq_rad[127:126]};
                    trial = {1'b0, sq_root, 2'b01};
                    sq_rem  <= (rem >= trial) ? rem - trial : rem;
                    sq_root <= {sq_root[62:0], rem >= trial};
                    sq_rad  <= sq_rad << 2;
                end else begin
                    logic [54:0] rr;
                    rr = dv_r << 1;
                    dv_r <= (rr >= dv_b) ? rr - dv_b : rr;
                    if (rr >= dv_b) dv_q[icnt - 7'd1] <= 1'b1;
                end
                icnt <= icnt - 7'd1;
                if (icnt == 7'd1) ist <= I_DONE;
            end
            default: ist <= I_IDLE;
        endcase
    end
    always_comb begin
        it_done = (ist == I_DONE);
        if (i_sqrt)        begin it_m = sq_root;    it_e = i_e;          it_st = (sq_rem != 67'd0); end
        else if (dv_q[64]) begin it_m = dv_q[64:1]; it_e = i_e;          it_st = dv_q[0] || (dv_r != 55'd0); end
        else               begin it_m = dv_q[63:0]; it_e = i_e - 16'sd1; it_st = (dv_r != 55'd0); end
    end

    always_comb begin
        early_valid_o  = (v3 && ea3 && byp3) || (v5 && ea5);
        early_result_o = (v5 && ea5) ? res5 : res3;
        early_flags_o  = (v5 && ea5) ? fl5 : fl3;
    end

    // Nothing may enter behind a divide or square root until it is back in the pipeline.
    wire in_iter = !(op_i[6:0] inside {7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111}) &&
                   (op_i[31:27] == 5'b00011 || op_i[31:27] == 5'b01011);
    logic hold;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                             hold <= 1'b0;
        else if (valid_i && ready_o && in_iter) hold <= 1'b1;
        else if (it_done || (v2 && (is_div || is_sqrt) && byp)) hold <= 1'b0;
    end
    assign ready_o = !hold;
    assign busy_o  = v1 || v2 || v3 || v4 || v5 || v6 || v7 || valid_o || (ist != I_IDLE);
endmodule
/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on WIDTHEXPAND */
/* verilator lint_on UNUSEDSIGNAL */
