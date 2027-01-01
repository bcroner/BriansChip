// RV64C: expands a 16-bit instruction to its 32-bit equivalent; 0 (illegal) if there is none.
// Adapted from BriansRISCV (rtl/pkg/riscv_mclass_pkg.sv, commit 91030e2).
module omnibus_rvc (
    input  logic [15:0] c16,
    output logic [31:0] inst
);
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [31:0] c_expand(input logic [15:0] c);
        logic [4:0]  rd, rs1, rs2, rdp, rs1p, rs2p;
        logic [11:0] imm6, imm;
        logic [20:0] joff;
        logic [12:0] boff;
        rd   = c[11:7];
        rs1  = c[11:7];
        rs2  = c[6:2];
        rdp  = {2'b01, c[4:2]};
        rs1p = {2'b01, c[9:7]};
        rs2p = {2'b01, c[4:2]};
        imm6 = {{7{c[12]}}, c[6:2]};
        joff = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
        boff = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};
        case ({c[15:13], c[1:0]})
            // ---- quadrant 0
            5'b000_00: begin  // C.ADDI4SPN
                imm = {2'b00, c[10:7], c[12:11], c[5], c[6], 2'b00};
                c_expand = (imm == '0) ? 32'h0 : {imm, 5'd2, 3'b000, rdp, 7'b0010011};
            end
            5'b010_00: begin  // C.LW
                imm = {5'd0, c[5], c[12:10], c[6], 2'b00};
                c_expand = {imm, rs1p, 3'b010, rdp, 7'b0000011};
            end
            5'b011_00: begin  // C.LD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                c_expand = {imm, rs1p, 3'b011, rdp, 7'b0000011};
            end
            5'b110_00: begin  // C.SW
                imm = {5'd0, c[5], c[12:10], c[6], 2'b00};
                c_expand = {imm[11:5], rs2p, rs1p, 3'b010, imm[4:0], 7'b0100011};
            end
            5'b001_00: begin  // C.FLD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                c_expand = {imm, rs1p, 3'b011, rdp, 7'b0000111};
            end
            5'b101_00: begin  // C.FSD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                c_expand = {imm[11:5], rs2p, rs1p, 3'b011, imm[4:0], 7'b0100111};
            end
            5'b111_00: begin  // C.SD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                c_expand = {imm[11:5], rs2p, rs1p, 3'b011, imm[4:0], 7'b0100011};
            end
            // ---- quadrant 1
            5'b000_01: c_expand = {imm6, rd, 3'b000, rd, 7'b0010011};                  // C.ADDI / C.NOP
            5'b001_01: c_expand = (rd == 5'd0) ? 32'h0 : {imm6, rd, 3'b000, rd, 7'b0011011};  // C.ADDIW
            5'b010_01: c_expand = {imm6, 5'd0, 3'b000, rd, 7'b0010011};               // C.LI
            5'b011_01: begin
                if (rd == 5'd2) begin  // C.ADDI16SP
                    imm = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'd0};
                    c_expand = (imm == '0) ? 32'h0 : {imm, 5'd2, 3'b000, 5'd2, 7'b0010011};
                end
                else if ({c[12], c[6:2]} == 6'd0) c_expand = 32'h0;
                else c_expand = {{15{c[12]}}, c[6:2], rd, 7'b0110111};                            // C.LUI
            end
            5'b100_01: begin
                case (c[11:10])
                    2'b00: c_expand = {6'b000000, c[12], c[6:2], rs1p, 3'b101, rs1p, 7'b0010011};  // C.SRLI
                    2'b01: c_expand = {6'b010000, c[12], c[6:2], rs1p, 3'b101, rs1p, 7'b0010011};  // C.SRAI
                    2'b10: c_expand = {imm6, rs1p, 3'b111, rs1p, 7'b0010011};                     // C.ANDI
                    default: begin
                        case ({c[12], c[6:5]})
                            3'b000: c_expand = {7'b0100000, rs2p, rs1p, 3'b000, rs1p, 7'b0110011};  // C.SUB
                            3'b001: c_expand = {7'b0000000, rs2p, rs1p, 3'b100, rs1p, 7'b0110011};  // C.XOR
                            3'b010: c_expand = {7'b0000000, rs2p, rs1p, 3'b110, rs1p, 7'b0110011};  // C.OR
                            3'b011: c_expand = {7'b0000000, rs2p, rs1p, 3'b111, rs1p, 7'b0110011};  // C.AND
                            3'b100: c_expand = {7'b0100000, rs2p, rs1p, 3'b000, rs1p, 7'b0111011};  // C.SUBW
                            3'b101: c_expand = {7'b0000000, rs2p, rs1p, 3'b000, rs1p, 7'b0111011};  // C.ADDW
                            default: c_expand = 32'h0;
                        endcase
                    end
                endcase
            end
            5'b101_01: c_expand = {joff[20], joff[10:1], joff[11], joff[19:12], 5'd0, 7'b1101111};   // C.J
            5'b110_01: c_expand = {boff[12], boff[10:5], 5'd0, rs1p, 3'b000, boff[4:1], boff[11], 7'b1100011};  // C.BEQZ
            5'b111_01: c_expand = {boff[12], boff[10:5], 5'd0, rs1p, 3'b001, boff[4:1], boff[11], 7'b1100011};  // C.BNEZ
            // ---- quadrant 2
            5'b000_10: c_expand = {6'b000000, c[12], c[6:2], rd, 3'b001, rd, 7'b0010011};      // C.SLLI
            5'b001_10: begin  // C.FLDSP
                imm = {3'd0, c[4:2], c[12], c[6:5], 3'b000};
                c_expand = {imm, 5'd2, 3'b011, rd, 7'b0000111};
            end
            5'b101_10: begin  // C.FSDSP
                imm = {3'd0, c[9:7], c[12:10], 3'b000};
                c_expand = {imm[11:5], rs2, 5'd2, 3'b011, imm[4:0], 7'b0100111};
            end
            5'b010_10: begin  // C.LWSP
                imm = {4'd0, c[3:2], c[12], c[6:4], 2'b00};
                c_expand = (rd == 5'd0) ? 32'h0 : {imm, 5'd2, 3'b010, rd, 7'b0000011};
            end
            5'b011_10: begin  // C.LDSP
                imm = {3'd0, c[4:2], c[12], c[6:5], 3'b000};
                c_expand = (rd == 5'd0) ? 32'h0 : {imm, 5'd2, 3'b011, rd, 7'b0000011};
            end
            5'b100_10: begin
                if (!c[12]) begin
                    if (rs2 == 5'd0) c_expand = (rs1 == 5'd0) ? 32'h0 : {12'd0, rs1, 3'b000, 5'd0, 7'b1100111};  // C.JR
                    else c_expand = {7'd0, rs2, 5'd0, 3'b000, rd, 7'b0110011};                                     // C.MV
                end
                else if (rs1 == 5'd0 && rs2 == 5'd0) c_expand = 32'h0010_0073;                                     // C.EBREAK
                else if (rs2 == 5'd0) c_expand = {12'd0, rs1, 3'b000, 5'd1, 7'b1100111};                           // C.JALR
                else c_expand = {7'd0, rs2, rd, 3'b000, rd, 7'b0110011};                                           // C.ADD
            end
            5'b110_10: begin  // C.SWSP
                imm = {4'd0, c[8:7], c[12:9], 2'b00};
                c_expand = {imm[11:5], rs2, 5'd2, 3'b010, imm[4:0], 7'b0100011};
            end
            5'b111_10: begin  // C.SDSP
                imm = {3'd0, c[9:7], c[12:10], 3'b000};
                c_expand = {imm[11:5], rs2, 5'd2, 3'b011, imm[4:0], 7'b0100011};
            end
            default: c_expand = 32'h0;   // reserved
        endcase
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
    assign inst = c_expand(c16);
endmodule
