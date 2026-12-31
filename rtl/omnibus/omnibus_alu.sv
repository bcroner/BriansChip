// RV64I integer ALU, plus the X-Omnibus flag ALU: one-cycle x86 EFLAGS / ARM NZCV results.
// Shadow flag layout (CSR 0x7C1): [0] SF/N  [1] ZF/Z  [2] CF/C  [3] OF/V  [4] PF (x86 parity)
module omnibus_alu (
    input  logic [31:0] inst,
    input  logic [63:0] pc,
    input  logic        rvc,              // 16 bits long: the next instruction is at pc + 2
    input  logic [63:0] rs1v,
    input  logic [63:0] rs2v,
    input  logic [63:0] imm,
    input  logic [4:0]  flags_in,
    output logic [63:0] result,
    output logic [4:0]  flags_out,
    output logic        branch_taken
);
    logic [6:0] opcode;
    logic [2:0] f3;
    assign opcode = inst[6:0];
    assign f3     = inst[14:12];

    logic [63:0] b;
    logic [31:0] w;
    logic        alt;
    assign b   = opcode[5] ? rs2v : imm;
    assign alt = inst[30] && (opcode[5] || f3 == 3'b101);

    // ---- X-Omnibus flag ALU
    logic [1:0]  sz;
    logic        with_c, arm_c, keep_c, sub;
    logic [63:0] xa, xb, xmask, xr;
    logic [64:0] wide;
    logic        cin, cout, sa, sb, sr;
    assign sz     = inst[26:25];
    assign with_c = inst[27];
    assign arm_c  = inst[28];
    assign keep_c = inst[29];
    assign sub    = f3[0];
    always_comb begin
        case (sz)
            2'd0:    xmask = 64'hFFFF_FFFF_FFFF_FFFF;
            2'd1:    xmask = 64'h0000_0000_FFFF_FFFF;
            2'd2:    xmask = 64'h0000_0000_0000_FFFF;
            default: xmask = 64'h0000_0000_0000_00FF;
        endcase
        xa  = rs1v & xmask;
        xb  = rs2v & xmask;
        cin = with_c && ((arm_c && sub) ? !flags_in[2] : flags_in[2]);
        case (f3)
            3'b000:  wide = {1'b0, xa} + {1'b0, xb} + {64'd0, cin};
            3'b001:  wide = {1'b0, xa} - {1'b0, xb} - {64'd0, cin};
            3'b010:  wide = {1'b0, xa & xb};
            3'b011:  wide = {1'b0, xa | xb};
            default: wide = {1'b0, xa ^ xb};
        endcase
        xr = wide[63:0] & xmask;
        case (sz)
            2'd0:    begin cout = wide[64]; sa = xa[63]; sb = xb[63]; sr = xr[63]; end
            2'd1:    begin cout = wide[32]; sa = xa[31]; sb = xb[31]; sr = xr[31]; end
            2'd2:    begin cout = wide[16]; sa = xa[15]; sb = xb[15]; sr = xr[15]; end
            default: begin cout = wide[8];  sa = xa[7];  sb = xb[7];  sr = xr[7];  end
        endcase
        flags_out[0] = sr;
        flags_out[1] = (xr == 64'd0);
        flags_out[2] = 1'b0;
        flags_out[3] = 1'b0;
        flags_out[4] = ~^xr[7:0];
        if (f3[2:1] == 2'b00) begin
            flags_out[2] = keep_c ? flags_in[2] : (cout ^ (arm_c && sub));
            flags_out[3] = sub ? ((sa != sb) && (sr != sa)) : ((sa == sb) && (sr != sa));
        end
    end

    // ---- SETcc: x86 condition codes 0..15, ARM condition codes 16..31
    logic cc;
    logic SF, ZF, CF, OF, PF;
    assign {PF, OF, CF, ZF, SF} = flags_in;
    always_comb begin
        if (!inst[24]) begin
            case (inst[23:21])
                3'd0: cc = OF;
                3'd1: cc = CF;
                3'd2: cc = ZF;
                3'd3: cc = CF || ZF;
                3'd4: cc = SF;
                3'd5: cc = PF;
                3'd6: cc = (SF != OF);
                default: cc = ZF || (SF != OF);
            endcase
            cc = cc ^ inst[20];
        end else begin
            case (inst[23:21])
                3'd0: cc = ZF;
                3'd1: cc = CF;
                3'd2: cc = SF;
                3'd3: cc = OF;
                3'd4: cc = CF && !ZF;
                3'd5: cc = (SF == OF);
                3'd6: cc = !ZF && (SF == OF);
                default: cc = 1'b1;
            endcase
            if (inst[23:21] != 3'd7) cc = cc ^ inst[20];
        end
    end

    // ---- RV64I
    logic lt, ltu;
    assign lt  = $signed(rs1v) < $signed(b);
    assign ltu = rs1v < b;
    always_comb begin
        w = 32'd0;
        result = 64'd0;
        case (opcode)
            7'b0110111: result = imm;
            7'b0010111: result = pc + imm;
            7'b1101111, 7'b1100111: result = pc + (rvc ? 64'd2 : 64'd4);
            7'b0010011, 7'b0110011: begin
                case (f3)
                    3'b000:  result = alt ? rs1v - b : rs1v + b;
                    3'b001:  result = rs1v << b[5:0];
                    3'b010:  result = {63'd0, lt};
                    3'b011:  result = {63'd0, ltu};
                    3'b100:  result = rs1v ^ b;
                    3'b101:  begin
                        if (alt) result = $signed(rs1v) >>> b[5:0];
                        else     result = rs1v >> b[5:0];
                    end
                    3'b110:  result = rs1v | b;
                    default: result = rs1v & b;
                endcase
            end
            7'b0011011, 7'b0111011: begin
                case (f3)
                    3'b000:  w = alt ? rs1v[31:0] - b[31:0] : rs1v[31:0] + b[31:0];
                    3'b001:  w = rs1v[31:0] << b[4:0];
                    default: begin
                        if (alt) w = $signed(rs1v[31:0]) >>> b[4:0];
                        else     w = rs1v[31:0] >> b[4:0];
                    end
                endcase
                result = {{32{w[31]}}, w};
            end
            7'b0001011: result = (f3 == 3'b101) ? {63'd0, cc} : xr;
            default:    result = rs1v + imm;          // load / store / AMO address
        endcase
    end

    logic beq, blt, bltu;
    assign beq  = (rs1v == rs2v);
    assign blt  = $signed(rs1v) < $signed(rs2v);
    assign bltu = rs1v < rs2v;
    always_comb begin
        case (f3)
            3'b000:  branch_taken = beq;
            3'b001:  branch_taken = !beq;
            3'b100:  branch_taken = blt;
            3'b101:  branch_taken = !blt;
            3'b110:  branch_taken = bltu;
            default: branch_taken = !bltu;
        endcase
    end
endmodule
