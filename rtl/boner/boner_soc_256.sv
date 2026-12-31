

module boner_soc_256 #(
    parameter int NUM_CLUSTERS = 64
)(
    input  logic         clk,
    input  logic         rst_n,
    input  logic [255:0] irq_sched_all,
    input  logic [255:0] core_run_all,
    // host port to one core's instruction or data memory
    input  logic         mem_we,
    input  logic [5:0]   mem_cluster,
    input  logic [1:0]   mem_core,
    input  logic         mem_dmem,
    input  logic [7:0]   mem_idx,
    input  logic [31:0]  mem_wdata,
    // Global 2SAT DMA Broadcast / Cluster-Targeted Port
    input  logic         dma_vreg_we,
    input  logic [63:0]  dma_cluster_mask,
    input  logic [3:0]   dma_core_mask,
    input  logic [4:0]   dma_vreg_idx,
    input  logic [255:0] dma_vreg_data,
    // Top-Level BriansOmnibus Snoop Ring Output
    output logic         noc_snoop_valid,
    output logic [63:0]  noc_snoop_addr,
    output logic [5:0]   noc_snoop_cluster_id,
    // 256-Way Early-Exit SAT Winner Detector
    output logic [255:0] all_cores_halted,
    output logic         any_sat_found,
    output logic [7:0]   sat_winner_core,
    output logic [63:0]  sat_winner_r10
);

    wire [63:0]  cl_snoop_valid;
    wire [63:0]  cl_snoop_addr [0:63];
    wire [255:0] cl_r10_flat   [0:63];

    // 64-Way Round-Robin Snoop Aggregator for BriansOmnibus
    logic [5:0] snoop_rr_ptr, snoop_grant_idx;
    logic       snoop_any;
    always_comb begin
        snoop_any       = 1'b0;
        snoop_grant_idx = snoop_rr_ptr;
        for (int k = 0; k < 64; k++) begin
            logic [5:0] idx;
            idx = snoop_rr_ptr + 6'(k);
            if (!snoop_any && cl_snoop_valid[idx]) begin
                snoop_any       = 1'b1;
                snoop_grant_idx = idx;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            snoop_rr_ptr <= 6'd0; noc_snoop_valid <= 1'b0;
            noc_snoop_addr <= 64'd0; noc_snoop_cluster_id <= 6'd0;
        end else begin
            noc_snoop_valid <= snoop_any;
            if (snoop_any) begin
                snoop_rr_ptr         <= snoop_grant_idx + 6'd1;
                noc_snoop_addr       <= cl_snoop_addr[snoop_grant_idx];
                noc_snoop_cluster_id <= snoop_grant_idx;
            end
        end
    end

    // Priority-encode first core among 0..255 that halts with non-zero SAT solution in x10
    always_comb begin
        any_sat_found   = 1'b0;
        sat_winner_core = 8'd0;
        sat_winner_r10  = 64'd0;
        for (int c = 0; c < 256; c++) begin
            logic [63:0] r10_val;
            r10_val = cl_r10_flat[c[7:2]][c[1:0] * 64 +: 64];
            if (!any_sat_found && all_cores_halted[c] && (r10_val != 64'd0)) begin
                any_sat_found   = 1'b1;
                sat_winner_core = 8'(c);
                sat_winner_r10  = r10_val;
            end
        end
    end

    wire [3:0] unused_grant [0:63];
    wire [63:0] unused_rdata [0:63];

    genvar g;
    generate
        for (g = 0; g < NUM_CLUSTERS; g = g + 1) begin : gen_soc_clusters
            boner_cluster #(
                .NUM_CORES    (4),
                .CORE_ID_BASE (g * 4)
            ) u_cluster (
                .clk               (clk),
                .rst_n             (rst_n),
                .irq_sched         (irq_sched_all[g * 4 +: 4]),
                .core_run          (core_run_all[g * 4 +: 4]),
                .mem_we            (mem_we && mem_cluster == 6'(g)),
                .mem_core          (mem_core),
                .mem_dmem          (mem_dmem),
                .mem_idx           (mem_idx),
                .mem_wdata         (mem_wdata),
                .dma_vreg_we       (dma_vreg_we & dma_cluster_mask[g]),
                .dma_core_mask     (dma_core_mask),
                .dma_vreg_idx      (dma_vreg_idx),
                .dma_vreg_data     (dma_vreg_data),
                .l1_req_valid      (4'b0000),
                .l1_req_we         (4'b0000),
                .l1_req_addr_flat  (256'd0),
                .l1_req_wdata_flat (256'd0),
                .l1_req_grant      (unused_grant[g]),
                .l1_rdata          (unused_rdata[g]),
                .snoop_valid       (cl_snoop_valid[g]),
                .snoop_addr        (cl_snoop_addr[g]),
                .core_r10_flat     (cl_r10_flat[g]),
                .core_halted       (all_cores_halted[g * 4 +: 4])
            );
        end
    endgenerate
endmodule
