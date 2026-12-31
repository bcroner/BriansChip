// BriansOmnibus page-watch TLB: 16 software-managed entries, guest page -> host page,
// with a per-page "holds translated code" bit that turns a store into an SMC trap.
// This is one collapsed lookup, not a page-table walker. A miss passes through untranslated.

module omnibus_mmu (
    input  logic        clk,
    input  logic        rst_n,

    // TLB & Code-Page Watch Configuration Interface
    input  logic        tlb_we,
    input  logic [3:0]  tlb_slot,
    input  logic [51:0] cfg_gva_vpn,
    input  logic [51:0] cfg_hpa_ppn,
    input  logic        cfg_is_jit_code,
    input  logic        cfg_valid,

    // Memory Access Lookup Interface
    input  logic        mem_req_valid,
    input  logic        mem_is_write,
    input  logic [63:0] guest_vaddr,
    output logic        tlb_hit,
    output logic [63:0] host_paddr,
    output logic        smc_trap_valid,
    output logic [63:0] smc_trap_gpa
);
    logic [15:0] tlb_valid;
    logic [15:0] tlb_is_jit_code;
    logic [51:0] tlb_gva_vpn [0:15];
    logic [51:0] tlb_hpa_ppn [0:15];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tlb_valid       <= 16'd0;
            tlb_is_jit_code <= 16'd0;
        end else if (tlb_we) begin
            tlb_valid[tlb_slot]       <= cfg_valid;
            tlb_is_jit_code[tlb_slot] <= cfg_is_jit_code;
            tlb_gva_vpn[tlb_slot]     <= cfg_gva_vpn;
            tlb_hpa_ppn[tlb_slot]     <= cfg_hpa_ppn;
        end
    end

    logic [51:0] req_vpn;
    logic [11:0] page_offset;
    assign req_vpn     = guest_vaddr[63:12];
    assign page_offset = guest_vaddr[11:0];

    logic [15:0] slot_match;
    genvar g;
    generate
        for (g = 0; g < 16; g = g + 1) begin : gen_tlb_match
            assign slot_match[g] = mem_req_valid && tlb_valid[g] && (tlb_gva_vpn[g] == req_vpn);
        end
    endgenerate

    always_comb begin
        tlb_hit        = |slot_match;
        host_paddr     = 64'd0;
        smc_trap_valid = 1'b0;
        smc_trap_gpa   = 64'd0;

        case (1'b1)
            slot_match[0]:  begin host_paddr = {tlb_hpa_ppn[0],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[0];  end
            slot_match[1]:  begin host_paddr = {tlb_hpa_ppn[1],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[1];  end
            slot_match[2]:  begin host_paddr = {tlb_hpa_ppn[2],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[2];  end
            slot_match[3]:  begin host_paddr = {tlb_hpa_ppn[3],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[3];  end
            slot_match[4]:  begin host_paddr = {tlb_hpa_ppn[4],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[4];  end
            slot_match[5]:  begin host_paddr = {tlb_hpa_ppn[5],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[5];  end
            slot_match[6]:  begin host_paddr = {tlb_hpa_ppn[6],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[6];  end
            slot_match[7]:  begin host_paddr = {tlb_hpa_ppn[7],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[7];  end
            slot_match[8]:  begin host_paddr = {tlb_hpa_ppn[8],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[8];  end
            slot_match[9]:  begin host_paddr = {tlb_hpa_ppn[9],  page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[9];  end
            slot_match[10]: begin host_paddr = {tlb_hpa_ppn[10], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[10]; end
            slot_match[11]: begin host_paddr = {tlb_hpa_ppn[11], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[11]; end
            slot_match[12]: begin host_paddr = {tlb_hpa_ppn[12], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[12]; end
            slot_match[13]: begin host_paddr = {tlb_hpa_ppn[13], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[13]; end
            slot_match[14]: begin host_paddr = {tlb_hpa_ppn[14], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[14]; end
            slot_match[15]: begin host_paddr = {tlb_hpa_ppn[15], page_offset}; smc_trap_valid = mem_is_write && tlb_is_jit_code[15]; end
            default: ;
        endcase

        if (smc_trap_valid) begin
            smc_trap_gpa = {req_vpn, page_offset};
        end
    end
endmodule
