// X-Omnibus CSRs.
//   0x7C0 OMNIBUS_MEM_MODE  bit 0: 0 = RVWMO, 1 = total store order (drives the store buffer)
//   0x7C1 OMNIBUS_FLAGS     [0] SF/N [1] ZF/Z [2] CF/C [3] OF/V [4] PF
module omnibus_isa_ext (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        csr_we,
    input  logic        flag_update_en,
    input  logic [11:0] csr_addr,
    input  logic [63:0] csr_wdata,
    output logic [63:0] csr_rdata,
    input  logic [4:0]  alu_flags,
    output logic [4:0]  shadow_flags,
    output logic        tso_mode_active
);
    logic       mem_mode_reg;
    logic [4:0] shadow_flags_reg;
    assign tso_mode_active = mem_mode_reg;
    assign shadow_flags    = shadow_flags_reg;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_mode_reg     <= 1'b0;
            shadow_flags_reg <= 5'd0;
        end else begin
            if (csr_we && csr_addr == 12'h7C0) mem_mode_reg <= csr_wdata[0];
            if (csr_we && csr_addr == 12'h7C1) shadow_flags_reg <= csr_wdata[4:0];
            else if (flag_update_en)           shadow_flags_reg <= alu_flags;
        end
    end
    always_comb begin
        case (csr_addr)
            12'h7C0: csr_rdata = {63'd0, mem_mode_reg};
            12'h7C1: csr_rdata = {59'd0, shadow_flags_reg};
            default: csr_rdata = 64'd0;
        endcase
    end
endmodule
