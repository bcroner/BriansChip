/* verilator lint_off UNUSEDSIGNAL */

module boner_omnibus_mmio (
    input  logic        aclk,
    input  logic        aresetn,
    input  logic [7:0]  s_axi_awaddr,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,
    input  logic [7:0]  s_axi_araddr,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,
    // combinational read of the doubleword at c_raddr (bits 2:0 ignored):
    // {register at +4, register at +0}, for a bus that wants data in the
    // cycle it presents the address
    input  logic [7:0]  c_raddr,
    output logic [63:0] c_rdata,
    // the search engine's clause reads when BASE_ADDR bit 31 is set (else its
    // clauses come from the 64-line table here)
    output logic         e_req_valid,
    input  logic         e_req_ready,
    output logic [27:0]  e_req_addr,
    input  logic         e_rsp_valid,
    input  logic [511:0] e_rsp_rdata,
    output logic         e_flush       // the engine is held in reset
);
    wire _unused_wstrb = &{1'b0, s_axi_wstrb};

    logic        soft_rst_n, snoop_sticky, host_l1_we_pulse;
    logic [3:0]  irq_reg, dma_core_mask;
    logic [63:0] last_snoop_addr;
    logic [31:0] host_l1_addr_lo, host_l1_wdata_lo, host_l1_wdata_hi;
    // host port to the cores' memories, and run control
    logic [7:0]  cmem_idx;
    logic        cmem_dmem, cmem_we;
    logic [1:0]  cmem_core;
    logic [31:0] cmem_wdata;
    logic [3:0]  core_run;

    // 2SAT Clause-Table SRAM + DMA Descriptor State
    logic [31:0]  dma_sram [0:255];
    logic [7:0]   dma_sram_widx;
    logic [15:0]  dma_base_addr, dma_edge_count, edges_streamed;
    logic [4:0]   dma_dst_vreg_base, last_vreg_idx;
    logic         dma_start_pulse, dma_busy, dma_done, dma_done_sticky;
    logic         mem_rd_en, vreg_wr_en;
    logic [15:0]  mem_rd_addr;
    logic [31:0]  mem_rd_data;
    logic [4:0]   vreg_wr_idx;
    logic [255:0] vreg_wr_data, last_vreg_data;

    always_ff @(posedge aclk) begin
        if (mem_rd_en) mem_rd_data <= dma_sram[mem_rd_addr[9:2]];
    end

    boner_dma_2sat u_dma_2sat (
        .clk               (aclk),
        .rst_n             (aresetn & soft_rst_n),
        .dma_start         (dma_start_pulse),
        .dma_base_addr     (dma_base_addr),
        .dma_edge_count    (dma_edge_count),
        .dma_dst_vreg_base (dma_dst_vreg_base),
        .dma_busy          (dma_busy),
        .dma_done          (dma_done),
        .edges_streamed    (edges_streamed),
        .mem_rd_en         (mem_rd_en),
        .mem_rd_addr       (mem_rd_addr),
        .mem_rd_data       (mem_rd_data),
        .vreg_wr_en        (vreg_wr_en),
        .vreg_wr_idx       (vreg_wr_idx),
        .vreg_wr_data      (vreg_wr_data)
    );

    logic [3:0]   l1_req_valid, l1_req_we, l1_req_grant, core_halted;
    logic [255:0] l1_req_addr_flat, l1_req_wdata_flat, core_r10_flat;
    logic [63:0]  l1_rdata, snoop_addr;
    logic         snoop_valid;

    always_comb begin
        l1_req_valid      = {3'b000, host_l1_we_pulse};
        l1_req_we         = {3'b000, host_l1_we_pulse};
        l1_req_addr_flat  = {192'd0, 32'd0, host_l1_addr_lo};
        l1_req_wdata_flat = {192'd0, host_l1_wdata_hi, host_l1_wdata_lo};
    end

    boner_cluster #(.NUM_CORES(4)) u_cluster (
        .clk(aclk), .rst_n(aresetn & soft_rst_n), .irq_sched(irq_reg),
        .core_run(core_run), .mem_we(cmem_we), .mem_core(cmem_core), .mem_dmem(cmem_dmem),
        .mem_idx(cmem_idx), .mem_wdata(cmem_wdata),
        .dma_vreg_we(vreg_wr_en), .dma_core_mask(dma_core_mask),
        .dma_vreg_idx(vreg_wr_idx), .dma_vreg_data(vreg_wr_data),
        .l1_req_valid(l1_req_valid), .l1_req_we(l1_req_we),
        .l1_req_addr_flat(l1_req_addr_flat), .l1_req_wdata_flat(l1_req_wdata_flat),
        .l1_req_grant(l1_req_grant), .l1_rdata(l1_rdata),
        .snoop_valid(snoop_valid), .snoop_addr(snoop_addr),
        .core_r10_flat(core_r10_flat), .core_halted(core_halted)
    );

    // ---------------- Hardware CDCL Decision-Stack & 4K Clause Engine (0x80..0x9C) ----------------
    logic [11:0]  cdcl_num_vars, cdcl_clause_widx;
    logic [15:0]  cdcl_num_beats;
    logic [27:0]  cdcl_base_addr;
    logic         cdcl_solve_start, cdcl_src_hbm;
    logic         cdcl_solve_busy, cdcl_sat_found, cdcl_unsat_proven, cdcl_aborted;
    logic [31:0]  cdcl_conflict_count, cdcl_decision_count;

    logic [511:0] cdcl_clause_ram [0:63];
    logic         cdcl_hbm_req_valid, cdcl_tab_rsp_valid;
    logic [27:0]  cdcl_hbm_req_addr;
    logic [511:0] cdcl_tab_rsp_rdata;
    assign e_req_valid = cdcl_hbm_req_valid && cdcl_src_hbm;
    assign e_req_addr  = cdcl_hbm_req_addr;
    assign e_flush     = !soft_rst_n;

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            cdcl_tab_rsp_valid <= 1'b0;
            cdcl_tab_rsp_rdata <= 512'd0;
        end else begin
            cdcl_tab_rsp_valid <= cdcl_hbm_req_valid && !cdcl_src_hbm && soft_rst_n;
            if (cdcl_hbm_req_valid) begin
                cdcl_tab_rsp_rdata <= cdcl_clause_ram[cdcl_hbm_req_addr[5:0]];
            end
        end
    end

    boner_cdcl_hbm_top #(
        .CAW(28),
        .MAX_DEPTH(4096)          // one level per variable: fewer cannot decide larger formulas
    ) u_cdcl_top (
        .clk              (aclk),
        .rst_n            (aresetn & soft_rst_n),
        .solve_start      (cdcl_solve_start),
        .num_vars         (cdcl_num_vars),
        .clause_base_addr (cdcl_base_addr),
        .clause_num_beats (cdcl_num_beats),
        .solve_busy       (cdcl_solve_busy),
        .sat_found        (cdcl_sat_found),
        .unsat_proven     (cdcl_unsat_proven),
        .aborted          (cdcl_aborted),
        .conflict_count   (cdcl_conflict_count),
        .decision_count   (cdcl_decision_count),
        .hbm_req_valid    (cdcl_hbm_req_valid),
        .hbm_req_ready    (cdcl_src_hbm ? e_req_ready : 1'b1),
        .hbm_req_addr     (cdcl_hbm_req_addr),
        .hbm_rsp_valid    (cdcl_src_hbm ? e_rsp_valid : cdcl_tab_rsp_valid),
        .hbm_rsp_rdata    (cdcl_src_hbm ? e_rsp_rdata : cdcl_tab_rsp_rdata)
    );

    wire aw_fire = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid;
    assign s_axi_awready = aw_fire; assign s_axi_wready = aw_fire; assign s_axi_bresp = 2'b00;

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            soft_rst_n <= 1'b0; irq_reg <= 4'b0; snoop_sticky <= 1'b0; last_snoop_addr <= 64'd0;
            host_l1_addr_lo <= 32'd0; host_l1_wdata_lo <= 32'd0; host_l1_wdata_hi <= 32'd0;
            host_l1_we_pulse <= 1'b0; dma_sram_widx <= 8'd0; dma_base_addr <= 16'd0;
            dma_edge_count <= 16'd0; dma_dst_vreg_base <= 5'd1; dma_core_mask <= 4'b0001; dma_start_pulse <= 1'b0;
            dma_done_sticky <= 1'b0; last_vreg_idx <= 5'd0; last_vreg_data <= 256'd0;
            cdcl_num_vars <= 12'd2; cdcl_num_beats <= 16'd1; cdcl_base_addr <= 28'd0;
            cdcl_solve_start <= 1'b0; cdcl_src_hbm <= 1'b0; cdcl_clause_widx <= 12'd0;
            cmem_idx <= 8'd0; cmem_dmem <= 1'b0; cmem_core <= 2'd0; cmem_we <= 1'b0; cmem_wdata <= 32'd0;
            core_run <= 4'd0;
            s_axi_bvalid <= 1'b0;
        end else begin
            host_l1_we_pulse <= 1'b0; dma_start_pulse <= 1'b0;
            cmem_we <= 1'b0;
            if (cmem_we) cmem_idx <= cmem_idx + 8'd1;
            if (snoop_valid) begin snoop_sticky <= 1'b1; last_snoop_addr <= snoop_addr; end
            if (dma_done) dma_done_sticky <= 1'b1;
            if (vreg_wr_en) begin last_vreg_idx <= vreg_wr_idx; last_vreg_data <= vreg_wr_data; end
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;
            if (aw_fire) begin
                s_axi_bvalid <= 1'b1;
                case (s_axi_awaddr)
                    8'h00: begin soft_rst_n <= s_axi_wdata[0]; irq_reg <= s_axi_wdata[11:8]; end
                    8'h04: if (s_axi_wdata[4]) snoop_sticky <= 1'b0;
                    8'h30: host_l1_addr_lo  <= s_axi_wdata;
                    8'h34: host_l1_wdata_lo <= s_axi_wdata;
                    8'h38: host_l1_wdata_hi <= s_axi_wdata;
                    8'h3C: host_l1_we_pulse <= s_axi_wdata[0];
                    8'h40: begin cmem_idx <= s_axi_wdata[7:0]; cmem_dmem <= s_axi_wdata[8]; cmem_core <= s_axi_wdata[13:12]; end
                    8'h44: begin cmem_we <= 1'b1; cmem_wdata <= s_axi_wdata; end
                    8'h48: core_run <= s_axi_wdata[3:0];
                    8'h50: dma_base_addr    <= s_axi_wdata[15:0];
                    8'h54: begin dma_edge_count <= s_axi_wdata[15:0]; dma_dst_vreg_base <= s_axi_wdata[20:16]; dma_core_mask <= (s_axi_wdata[27:24] == 4'd0) ? 4'b0001 : s_axi_wdata[27:24]; end
                    8'h58: begin
                        dma_start_pulse <= s_axi_wdata[0];
                        if (s_axi_wdata[0]) dma_done_sticky <= 1'b0;   // not the last transfer's done
                    end
                    8'h5C: if (s_axi_wdata[1]) dma_done_sticky <= 1'b0;
                    8'h60: dma_sram_widx    <= s_axi_wdata[7:0];
                    8'h64: begin dma_sram[dma_sram_widx] <= s_axi_wdata; dma_sram_widx <= dma_sram_widx + 8'd1; end
                    8'h80: if (!cdcl_solve_busy) begin cdcl_num_vars <= s_axi_wdata[11:0]; cdcl_num_beats <= {4'd0, s_axi_wdata[27:16]}; end
                    8'h84: if (!cdcl_solve_busy) begin cdcl_base_addr <= s_axi_wdata[27:0]; cdcl_src_hbm <= s_axi_wdata[31]; end
                    8'h88: cdcl_solve_start <= s_axi_wdata[0];
                    8'h98: cdcl_clause_widx <= s_axi_wdata[11:0];
                    8'h9C: begin
                        cdcl_clause_ram[cdcl_clause_widx[9:4]][cdcl_clause_widx[3:0]*32 +: 32] <= s_axi_wdata;
                        cdcl_clause_widx <= cdcl_clause_widx + 12'd1;
                    end
                    default: ;
                endcase
            end
        end
    end

    function automatic logic [31:0] rd_mux(input logic [7:0] a);
        case (a)
            8'h00: rd_mux = {20'd0, irq_reg, 7'd0, soft_rst_n};
            8'h04: rd_mux = {20'd0, l1_req_grant, 3'd0, snoop_sticky, core_halted};
            8'h08: rd_mux = last_snoop_addr[31:0];
            8'h10: rd_mux = core_r10_flat[31:0];
            8'h14: rd_mux = core_r10_flat[95:64];
            8'h18: rd_mux = core_r10_flat[159:128];
            8'h1C: rd_mux = core_r10_flat[223:192];
            8'h20: rd_mux = core_r10_flat[63:32];
            8'h24: rd_mux = core_r10_flat[127:96];
            8'h28: rd_mux = core_r10_flat[191:160];
            8'h2C: rd_mux = core_r10_flat[255:224];
            8'h40: rd_mux = {18'd0, cmem_core, 3'd0, cmem_dmem, cmem_idx};
            8'h48: rd_mux = {24'd0, core_halted, core_run};
            8'h5C: rd_mux = {edges_streamed, 9'd0, last_vreg_idx, dma_done_sticky, dma_busy};
            8'h70: rd_mux = last_vreg_data[31:0];
            8'h74: rd_mux = last_vreg_data[63:32];
            8'h80: rd_mux = {4'd0, cdcl_num_beats[11:0], 4'd0, cdcl_num_vars};
            8'h84: rd_mux = {cdcl_src_hbm, 3'd0, cdcl_base_addr};
            8'h88: rd_mux = {31'd0, cdcl_solve_start};
            8'h8C: rd_mux = {cdcl_conflict_count[15:0], 12'd0, cdcl_aborted, cdcl_unsat_proven, cdcl_sat_found, cdcl_solve_busy};
            8'h90: rd_mux = cdcl_decision_count;
            8'h94: rd_mux = cdcl_conflict_count;
            default: rd_mux = 32'd0;
        endcase
    endfunction

    assign c_rdata = {rd_mux({c_raddr[7:3], 3'b100}), rd_mux({c_raddr[7:3], 3'b000})};

    wire ar_fire = s_axi_arvalid && !s_axi_rvalid;
    assign s_axi_arready = ar_fire; assign s_axi_rresp = 2'b00;
    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin s_axi_rvalid <= 1'b0; s_axi_rdata <= 32'd0; end
        else begin
            if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 1'b0;
            if (ar_fire) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= rd_mux(s_axi_araddr);
            end
        end
    end
endmodule
