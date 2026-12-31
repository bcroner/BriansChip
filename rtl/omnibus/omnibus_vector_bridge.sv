// Maps guest SIMD registers onto the 512-bit vector file, the same way the translator does:
//   01 = x86  YMM0-15          -> v16-v31; a write clears bits 511:256
//   10 = ARM  V0-11, V16-31    -> v4-v15, v16-v31; low 128 bits. V12-V15 have no home: writes are
//                                 dropped and reads return 0.
//   00 = native                -> v0-v31, low 256 bits
module omnibus_vector_bridge (
    input  logic         vreg_we,
    input  logic [1:0]   guest_isa_mode,
    input  logic [4:0]   guest_vreg_idx,
    input  logic [255:0] guest_vreg_wdata,
    output logic [255:0] guest_vreg_rdata,
    output logic [4:0]   rvv_vreg_addr,
    output logic         rvv_vreg_we,
    output logic [511:0] rvv_vreg_wdata,
    output logic [63:0]  rvv_byte_mask,
    input  logic [511:0] rvv_vreg_rdata
);
    logic arm_none;
    assign arm_none = (guest_vreg_idx[4:2] == 3'b011);
    always_comb begin
        rvv_vreg_we    = vreg_we;
        rvv_vreg_wdata = {256'd0, guest_vreg_wdata};
        case (guest_isa_mode)
            2'b01: begin
                rvv_vreg_addr    = {1'b1, guest_vreg_idx[3:0]};
                rvv_byte_mask    = 64'hFFFF_FFFF_FFFF_FFFF;
                guest_vreg_rdata = rvv_vreg_rdata[255:0];
            end
            2'b10: begin
                rvv_vreg_addr    = guest_vreg_idx[4] ? guest_vreg_idx : guest_vreg_idx + 5'd4;
                rvv_vreg_we      = vreg_we && !arm_none;
                rvv_byte_mask    = 64'h0000_0000_0000_FFFF;
                guest_vreg_rdata = arm_none ? 256'd0 : {128'd0, rvv_vreg_rdata[127:0]};
            end
            default: begin
                rvv_vreg_addr    = guest_vreg_idx;
                rvv_byte_mask    = 64'h0000_0000_FFFF_FFFF;
                guest_vreg_rdata = rvv_vreg_rdata[255:0];
            end
        endcase
    end
endmodule
