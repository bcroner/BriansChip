// X-Omnibus state and its CSRs.
//   MEM_MODE  bit 0: 0 = RVWMO, 1 = total store order (drives the store buffer)
//   FLAGS     [0] SF/N [1] ZF/Z [2] CF/C [3] OF/V [4] PF
//   CTL       bit 0: user mode may use X-Omnibus; bit 1: user mode has changed FLAGS or MEM_MODE
//             since the bit was last cleared, so an operating system knows when it must save them
// Each of the first two has two addresses: 0x7C0 / 0x7C1 for machine mode, 0x800 / 0x801 for every
// mode. CTL is 0x5C0, for supervisor mode. The hart checks privilege; this module only stores.
module omnibus_isa_ext (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        user_mode,
    input  logic        csr_we,
    input  logic        flag_update_en,
    input  logic [11:0] csr_addr,
    input  logic [63:0] csr_wdata,
    output logic [63:0] csr_rdata,
    output logic        user_enable,
    input  logic [4:0]  alu_flags,
    output logic [4:0]  shadow_flags,
    output logic        tso_mode_active
);
    logic       mem_mode_reg, enable_reg, dirty_reg;
    logic [4:0] shadow_flags_reg;
    logic       is_mode, is_flags;
    assign is_mode  = (csr_addr == 12'h7C0) || (csr_addr == 12'h800);
    assign is_flags = (csr_addr == 12'h7C1) || (csr_addr == 12'h801);
    assign tso_mode_active = mem_mode_reg;
    assign shadow_flags    = shadow_flags_reg;
    assign user_enable     = enable_reg;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_mode_reg     <= 1'b0;
            shadow_flags_reg <= 5'd0;
            enable_reg       <= 1'b0;
            dirty_reg        <= 1'b0;
        end else begin
            if (csr_we && is_mode)   mem_mode_reg <= csr_wdata[0];
            if (csr_we && is_flags)  shadow_flags_reg <= csr_wdata[4:0];
            else if (flag_update_en) shadow_flags_reg <= alu_flags;
            if (csr_we && csr_addr == 12'h5C0) {dirty_reg, enable_reg} <= csr_wdata[1:0];
            else if (user_mode && (flag_update_en || (csr_we && (is_mode || is_flags)))) dirty_reg <= 1'b1;
        end
    end
    always_comb begin
        csr_rdata = 64'd0;
        if (is_mode)  csr_rdata = {63'd0, mem_mode_reg};
        if (is_flags) csr_rdata = {59'd0, shadow_flags_reg};
        if (csr_addr == 12'h5C0) csr_rdata = {62'd0, dirty_reg, enable_reg};
    end
endmodule
