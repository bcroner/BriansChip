// BriansOmnibus instruction decoder: RV64IMAFD (compressed code arrives expanded) + Zicsr + Zifencei, the
// vector subset of omnibus_vector_unit.sv, and the X-Omnibus custom-0 ops.
//
// X-Omnibus (opcode 0x0B, R-type). Results are zero-extended from the operand size.
//   funct3  000 ADD.F   001 SUB.F   010 AND.F   011 OR.F   100 XOR.F
//           101 SETcc   rd = condition(rs2 field) ? 1 : 0, reads CSR 0x7C1
//   funct7  [1:0] operand size: 0 = 64, 1 = 32, 2 = 16, 3 = 8 bits
//           [2]   add the carry in (ADC / SBB)
//           [3]   ARM carry rule: on SUB, C = NOT borrow
//           [4]   leave CF alone (x86 INC / DEC)
module omnibus_decoder (
    input  logic [31:0] inst,
    output logic [4:0]  rs1,
    output logic [4:0]  rs2,
    output logic [4:0]  rd,
    output logic [11:0] csr_addr,
    output logic [4:0]  cls,
    output logic [63:0] imm,
    output logic        use_rs1,
    output logic        use_rs2,
    output logic        writes_rd,
    output logic        late_result,       // rd is produced in MEM, not EX
    output logic        flag_update_en,
    output logic        is_omnibus_custom,
    output logic        illegal
);
    localparam logic [4:0] C_ALU = 5'd0, C_BRANCH = 5'd1, C_JAL = 5'd2, C_JALR = 5'd3,
        C_LOAD = 5'd4, C_STORE = 5'd5, C_AMO = 5'd6, C_MULDIV = 5'd7, C_SYS = 5'd8,
        C_FENCE = 5'd9, C_FENCEI = 5'd10, C_VSET = 5'd11, C_VLOAD = 5'd12,
        C_VSTORE = 5'd13, C_VALU = 5'd14, C_XOMNI = 5'd15, C_FP = 5'd16, C_VFP = 5'd17;

    logic [6:0] opcode, funct7;
    logic [2:0] funct3;
    logic [5:0] funct6;
    logic       vx, vm;
    assign opcode   = inst[6:0];
    assign rd       = inst[11:7];
    assign funct3   = inst[14:12];
    assign rs1      = inst[19:15];
    assign rs2      = inst[24:20];
    assign funct7   = inst[31:25];
    assign funct6   = inst[31:26];
    assign vm       = inst[25];
    assign csr_addr = inst[31:20];

    logic [63:0] imm_i, imm_s, imm_b, imm_u, imm_j;
    assign imm_i = {{52{inst[31]}}, inst[31:20]};
    assign imm_s = {{52{inst[31]}}, inst[31:25], inst[11:7]};
    assign imm_b = {{51{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
    assign imm_u = {{32{inst[31]}}, inst[31:12], 12'd0};
    assign imm_j = {{43{inst[31]}}, inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};

    logic vwidth_ok;
    assign vwidth_ok = (funct3 == 3'b000) || (funct3 == 3'b101) || (funct3 == 3'b110) || (funct3 == 3'b111);

    always_comb begin
        cls = C_ALU; imm = imm_i; use_rs1 = 1'b0; use_rs2 = 1'b0; writes_rd = 1'b0;
        late_result = 1'b0; flag_update_en = 1'b0; is_omnibus_custom = 1'b0; illegal = 1'b0;
        vx = 1'b0;
        case (opcode)
            7'b0110111, 7'b0010111: begin imm = imm_u; writes_rd = 1'b1; end           // LUI, AUIPC
            7'b1101111: begin cls = C_JAL;  imm = imm_j; writes_rd = 1'b1; end
            7'b1100111: begin cls = C_JALR; use_rs1 = 1'b1; writes_rd = 1'b1; illegal = (funct3 != 3'b000); end
            7'b1100011: begin
                cls = C_BRANCH; imm = imm_b; use_rs1 = 1'b1; use_rs2 = 1'b1;
                illegal = (funct3 == 3'b010) || (funct3 == 3'b011);
            end
            7'b0000011: begin
                cls = C_LOAD; use_rs1 = 1'b1; writes_rd = 1'b1; late_result = 1'b1;
                illegal = (funct3 == 3'b111);
            end
            7'b0100011: begin
                cls = C_STORE; imm = imm_s; use_rs1 = 1'b1; use_rs2 = 1'b1;
                illegal = funct3[2];
            end
            7'b0010011: begin                                                          // OP-IMM
                use_rs1 = 1'b1; writes_rd = 1'b1;
                if (funct3 == 3'b001) illegal = (funct6 != 6'd0);
                if (funct3 == 3'b101) illegal = (funct6 != 6'd0) && (funct6 != 6'b010000);
            end
            7'b0011011: begin                                                          // OP-IMM-32
                use_rs1 = 1'b1; writes_rd = 1'b1;
                case (funct3)
                    3'b000:  illegal = 1'b0;
                    3'b001:  illegal = (funct7 != 7'd0);
                    3'b101:  illegal = (funct7 != 7'd0) && (funct7 != 7'b0100000);
                    default: illegal = 1'b1;
                endcase
            end
            7'b0110011, 7'b0111011: begin                                              // OP, OP-32
                use_rs1 = 1'b1; use_rs2 = 1'b1; writes_rd = 1'b1;
                if (funct7 == 7'b0000001) begin
                    cls = C_MULDIV;
                    illegal = opcode[3] && (funct3 == 3'b001 || funct3 == 3'b010 || funct3 == 3'b011);
                end else if (funct7 == 7'b0100000) begin
                    illegal = (funct3 != 3'b000) && (funct3 != 3'b101);
                end else begin
                    illegal = (funct7 != 7'd0) ||
                              (opcode[3] && funct3 != 3'b000 && funct3 != 3'b001 && funct3 != 3'b101);
                end
            end
            7'b0101111: begin                                                          // AMO
                cls = C_AMO; use_rs1 = 1'b1; use_rs2 = 1'b1; writes_rd = 1'b1; late_result = 1'b1;
                case (inst[31:27])
                    5'b00000, 5'b00001, 5'b00011, 5'b00100, 5'b01000, 5'b01100,
                    5'b10000, 5'b10100, 5'b11000, 5'b11100: illegal = 1'b0;
                    5'b00010: illegal = (rs2 != 5'd0);
                    default:  illegal = 1'b1;
                endcase
                if (funct3 != 3'b010 && funct3 != 3'b011) illegal = 1'b1;
            end
            7'b0001111: begin
                cls = (funct3 == 3'b001) ? C_FENCEI : C_FENCE;
                illegal = (funct3 > 3'b001);
            end
            7'b1110011: begin
                cls = C_SYS;
                if (funct3 == 3'b000) begin
                    illegal = (inst != 32'h0000_0073) && (inst != 32'h0010_0073) &&    // ecall, ebreak
                              (inst != 32'h3020_0073) && (inst != 32'h1020_0073) &&    // mret, sret
                              (inst != 32'h1050_0073) &&                               // wfi
                              !(funct7 == 7'b0001001 && rd == 5'd0);                   // sfence.vma
                end else begin
                    illegal = (funct3 == 3'b100);
                    use_rs1 = !funct3[2]; writes_rd = 1'b1; late_result = 1'b1;
                end
            end
            7'b0000111, 7'b0100111: begin                                              // FLW, FLD, FSW, FSD, vle<eew>.v, vse<eew>.v
                use_rs1 = 1'b1;
                if (funct3 == 3'b010 || funct3 == 3'b011) begin
                    cls = opcode[5] ? C_STORE : C_LOAD;                                // the CPU routes the data to the FP registers
                    if (opcode[5]) imm = imm_s;
                end else begin
                    cls = opcode[5] ? C_VSTORE : C_VLOAD;
                    illegal = !vwidth_ok || (inst[31:26] != 6'd0) || !vm || (rs2 != 5'd0);
                end
            end
            7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111: begin                      // FMADD, FMSUB, FNMSUB, FNMADD
                cls = C_FP; illegal = inst[26];
            end
            7'b1010011: begin                                                          // OP-FP
                cls = C_FP;
                illegal = inst[26];                                                    // S and D only
                case (inst[31:27])
                    5'b00000, 5'b00001, 5'b00010, 5'b00011: ;                          // FADD, FSUB, FMUL, FDIV
                    5'b01011: if (rs2 != 5'd0) illegal = 1'b1;                         // FSQRT
                    5'b00100: if (funct3 > 3'b010) illegal = 1'b1;                     // FSGNJ*
                    5'b00101: if (funct3 > 3'b001) illegal = 1'b1;                     // FMIN, FMAX
                    5'b01000: if (rs2 != {4'd0, !inst[25]}) illegal = 1'b1;            // FCVT.S.D, FCVT.D.S
                    5'b10100: begin                                                    // FLE, FLT, FEQ
                        writes_rd = 1'b1; late_result = 1'b1;
                        if (funct3 > 3'b010) illegal = 1'b1;
                    end
                    5'b11000: begin                                                    // FCVT.int.fmt
                        writes_rd = 1'b1; late_result = 1'b1;
                        if (rs2[4:2] != 3'd0) illegal = 1'b1;
                    end
                    5'b11010: begin use_rs1 = 1'b1; if (rs2[4:2] != 3'd0) illegal = 1'b1; end      // FCVT.fmt.int
                    5'b11100: begin                                                    // FMV.X.fmt, FCLASS
                        writes_rd = 1'b1; late_result = 1'b1;
                        if (rs2 != 5'd0 || funct3 > 3'b001) illegal = 1'b1;
                    end
                    5'b11110: begin use_rs1 = 1'b1; if (rs2 != 5'd0 || funct3 != 3'b000) illegal = 1'b1; end   // FMV.fmt.X
                    default:  illegal = 1'b1;
                endcase
            end
            7'b1010111: begin
                if (funct3 == 3'b111) begin                                            // vsetvli, vsetivli, vsetvl
                    cls = C_VSET; writes_rd = 1'b1; late_result = 1'b1;
                    use_rs1 = (inst[31:30] != 2'b11);
                    use_rs2 = (inst[31:30] == 2'b10);
                    illegal = (inst[31:30] == 2'b10) && (inst[29:25] != 5'd0);
                end else if (funct3 == 3'b001 || funct3 == 3'b101) begin               // OPFVV, OPFVF
                    cls = C_VFP;
                    case (funct6)
                        6'b000000, 6'b000010, 6'b000100, 6'b000110, 6'b001000, 6'b001001, 6'b001010,   // add, sub, min, max, sgnj*
                        6'b011000, 6'b011001, 6'b011011, 6'b011100, 6'b100000, 6'b100100,              // mfeq, mfle, mflt, mfne, div, mul
                        6'b101000, 6'b101001, 6'b101010, 6'b101011,
                        6'b101100, 6'b101101, 6'b101110, 6'b101111: illegal = !vm;                     // fused multiply-add
                        6'b011101, 6'b011111, 6'b100001, 6'b100111: illegal = !vm || !funct3[2];       // mfgt, mfge, rdiv, rsub
                        6'b010000: begin                                               // vfmv.f.s, vfmv.s.f
                            cls = C_VALU; illegal = !vm || (funct3[2] ? (rs2 != 5'd0) : (rs1 != 5'd0));
                        end
                        6'b010111: begin                                               // vfmv.v.f, vfmerge.vfm
                            cls = C_VALU; illegal = !funct3[2] || (vm ? (rs2 != 5'd0) : (rd == 5'd0));
                        end
                        6'b010010: illegal = !vm || funct3[2] || (rs1[4:3] != 2'b00) || (rs1[2:1] == 2'b10);  // vfcvt.*
                        6'b010011: illegal = !vm || funct3[2] || (rs1 != 5'd0 && rs1 != 5'b10000);     // vfsqrt, vfclass
                        default:   illegal = 1'b1;
                    endcase
                end else begin
                    cls = C_VALU;
                    vx = (funct3 == 3'b100) || (funct3 == 3'b110);
                    use_rs1 = vx;
                    if (funct3 == 3'b010 && funct6 == 6'b010000) begin                 // vmv.x.s
                        writes_rd = 1'b1; late_result = 1'b1;
                        illegal = (rs1 != 5'd0) || !vm;
                    end else if (funct3 == 3'b010 && funct6 == 6'b010010) begin        // vzext.vf2/4/8, vsext.vf2/4/8
                        illegal = !vm || (rs1[4:3] != 2'b00) || (rs1[2:1] == 2'b00);
                    end else if (funct3 == 3'b010) begin                               // vredsum.vs, vmul.vv
                        illegal = !vm || !((funct6 == 6'b000000) || (funct6 == 6'b100101));
                    end else if (funct3 == 3'b110) begin                               // vmv.s.x, vmul.vx
                        illegal = !vm || !((funct6 == 6'b010000 && rs2 == 5'd0) || (funct6 == 6'b100101));
                    end else if (funct3 == 3'b000 || funct3 == 3'b011 || funct3 == 3'b100) begin
                        case (funct6)
                            6'b000000, 6'b001001, 6'b001010, 6'b001011,                // add, and, or, xor
                            6'b100101, 6'b101000, 6'b101001,                           // sll, srl, sra
                            6'b011000, 6'b011001, 6'b011100, 6'b011101: illegal = !vm; // mseq, msne, msleu, msle
                            6'b000010, 6'b000100, 6'b000101, 6'b000110, 6'b000111,     // sub, min/max
                            6'b011010, 6'b011011: illegal = !vm || (funct3 == 3'b011); // msltu, mslt
                            6'b001100: illegal = !vm || (funct3 != 3'b000);            // vrgather.vv
                            6'b000011, 6'b001110, 6'b001111,                           // rsub, slides
                            6'b011110, 6'b011111: illegal = !vm || (funct3 == 3'b000); // msgtu, msgt
                            6'b010111: illegal = vm ? (rs2 != 5'd0) : (rd == 5'd0);    // vmv.v.*, vmerge
                            default:   illegal = 1'b1;
                        endcase
                    end else illegal = 1'b1;
                end
            end
            7'b0001011: begin                                                          // X-Omnibus custom-0
                cls = C_XOMNI; is_omnibus_custom = 1'b1; writes_rd = 1'b1;
                use_rs1 = (funct3 != 3'b101); use_rs2 = (funct3 != 3'b101);
                flag_update_en = (funct3 < 3'b101);
                illegal = (funct3 > 3'b101) || (funct7[6:5] != 2'b00) || (funct3 == 3'b101 && funct7 != 7'd0);
            end
            default: illegal = 1'b1;
        endcase
        if (illegal) begin
            writes_rd = 1'b0; flag_update_en = 1'b0; is_omnibus_custom = 1'b0; late_result = 1'b0;
        end
    end
endmodule
