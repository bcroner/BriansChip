// BriansOmnibus SoC: the quad cluster plus its devices. The addresses it shares with QEMU's
// `virt` machine (finisher, CLINT, UART, RAM) are the same, so one firmware image runs on both.
//
//   0x0010_0000  test finisher     write 0x5555 = pass, (code << 16) | 0x3333 = fail
//   0x0200_0000  CLINT             msip, mtimecmp, mtime
//   0x0C00_0000  PLIC              contexts 2h (hart h, M mode) and 2h+1 (S mode); source 10 is the UART
//   0x1000_0000  UART (16550)
//   0x2000_0000  SMC trap unit     see below
//   0x3000_0000  AppleSMC window   \ brought out on the host port: the hypervisor side
//   0x3000_1000  VirtIO window     / answers them
//   0x3000_2000  BriansBonerCores 3SAT/2SAT accelerator
//   0x8000_0000  RAM
//
// SMC trap unit (64-bit registers):
//   0x00 STATUS     [0] pending, [9:8] hart; write 1 to bit 0 to clear
//   0x08 FAULT_GPA  guest address of the trapped store
//   0x10 COUNT      SMC traps since reset
//   0x18 IRQ_MASK   harts that also get an external interrupt while pending
//   0x20 TLB_GVA    guest page number
//   0x28 TLB_HPA    host page number
//   0x30 TLB_CTRL   [3:0] slot, [8] page holds translated code, [9] valid; a write loads the slot
module omnibus_soc #(
    parameter logic [63:0] RAM_BYTES = 64'h0000_0000_8000_0000,
    parameter logic [63:0] HART_BASE = 64'd0,
    parameter int PAW = 32,
    parameter int HARTS = 4
)(
    input  logic         clk,
    input  logic         rst_n,

    output logic         mem_req,
    output logic         mem_we,
    output logic [63:0]  mem_addr,
    output logic [255:0] mem_wdata,
    output logic [31:0]  mem_wstrb,
    input  logic         mem_ack,
    input  logic [255:0] mem_rdata,

    // another die wrote this line of RAM
    input  logic         ext_inval,
    input  logic [63:0]  ext_inval_addr,

    // other dies: addresses with bit 47 set, one dword at a time
    output logic         ext_req,
    output logic         ext_we,
    output logic [63:0]  ext_addr,
    output logic [63:0]  ext_wdata,
    output logic [7:0]   ext_wstrb,
    input  logic         ext_ack,
    input  logic [63:0]  ext_rdata,

    // AppleSMC and VirtIO windows
    output logic         host_req,
    output logic         host_we,
    output logic         mmio_applesmc_sel,
    output logic         mmio_virtio_sel,
    output logic [11:0]  host_addr,
    output logic [63:0]  host_wdata,
    input  logic         host_ack,
    input  logic [63:0]  host_rdata,

    output logic         uart_tx_valid,
    output logic [7:0]   uart_tx_data,
    input  logic         uart_rx_valid,
    input  logic [7:0]   uart_rx_data,
    output logic         uart_rx_ready,

    output logic         finish_valid,
    output logic [31:0]  finish_code,

    output logic         smc_irq_pending,
    output logic [63:0]  smc_fault_gpa,
    output logic [3:0]   core_tso_en,
    output logic [3:0]   snoop_invalidate_mask,

    output logic [3:0]   commit_valid,
    output logic [255:0] commit_pc,
    output logic [127:0] commit_inst,
    output logic [3:0]   commit_we,
    output logic [19:0]  commit_rd,
    output logic [255:0] commit_data
);
    logic         io_req, io_we, io_ack;
    logic [63:0]  io_addr, io_wdata, io_rdata;
    logic [7:0]   io_wstrb;
    logic         tlb_we, cfg_jit, cfg_valid;
    logic [3:0]   tlb_slot, irq_soft, irq_timer, irq_ext, irq_sext, plic_m, core_smc;
    logic [51:0]  cfg_gva, cfg_hpa;
    logic [63:0]  mtime;
    logic [255:0] core_smc_gpa;

    omnibus_quad_cluster #(.HARTS(HARTS), .RAM_BYTES(RAM_BYTES), .HART_BASE(HART_BASE), .PAW(PAW)) u_cluster (
        .clk(clk), .rst_n(rst_n), .ext_inval(ext_inval), .ext_inval_addr(ext_inval_addr),
        .mem_req(mem_req), .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata),
        .mem_wstrb(mem_wstrb), .mem_ack(mem_ack), .mem_rdata(mem_rdata),
        .io_req(io_req), .io_we(io_we), .io_addr(io_addr), .io_wdata(io_wdata), .io_wstrb(io_wstrb),
        .io_ack(io_ack), .io_rdata(io_rdata),
        .tlb_we(tlb_we), .tlb_slot(tlb_slot), .cfg_gva_vpn(cfg_gva), .cfg_hpa_ppn(cfg_hpa),
        .cfg_is_jit_code(cfg_jit), .cfg_valid(cfg_valid),
        .irq_software(irq_soft), .irq_timer(irq_timer), .irq_external(irq_ext), .irq_s_external(irq_sext), .mtime(mtime),
        .core_tso_en(core_tso_en), .core_smc_trap(core_smc), .core_smc_gpa(core_smc_gpa),
        .snoop_invalidate_mask(snoop_invalidate_mask),
        .commit_valid(commit_valid), .commit_pc(commit_pc), .commit_inst(commit_inst),
        .commit_we(commit_we), .commit_rd(commit_rd), .commit_data(commit_data)
    );

    logic sel_ext;
    assign sel_ext   = (io_addr[63:47] == 17'd1);
    assign ext_req   = io_req && sel_ext;
    assign ext_we    = io_we;
    assign ext_addr  = io_addr;
    assign ext_wdata = io_wdata;
    assign ext_wstrb = io_wstrb;
    logic sel_fin, sel_clint, sel_uart, sel_smc, sel_apple, sel_virtio, sel_boner, sel_host, sel_plic;
    assign sel_plic   = !sel_ext && (io_addr[30:26] == 5'b00011);
    assign sel_fin    = !sel_ext && (io_addr[30:12] == 19'h00100);
    assign sel_clint  = !sel_ext && (io_addr[30:16] == 15'h0200);
    assign sel_uart   = !sel_ext && (io_addr[30:12] == 19'h10000);
    assign sel_smc    = !sel_ext && (io_addr[30:12] == 19'h20000);
    assign sel_apple  = !sel_ext && (io_addr[30:12] == 19'h30000);
    assign sel_virtio = !sel_ext && (io_addr[30:12] == 19'h30001);
    assign sel_boner  = !sel_ext && (io_addr[30:12] == 19'h30002);
    assign sel_host   = sel_apple || sel_virtio;

    assign host_req          = io_req && sel_host;
    assign host_we           = io_we;
    assign host_addr         = io_addr[11:0];
    assign host_wdata        = io_wdata;
    assign mmio_applesmc_sel = io_req && sel_apple;
    assign mmio_virtio_sel   = io_req && sel_virtio;

    // ---- accelerator: AXI4-Lite, 32-bit registers
    logic        bn_awready, bn_wready, bn_bvalid, bn_arready, bn_rvalid, bn_sent;
    logic [1:0]  bn_bresp, bn_rresp;
    logic [31:0] bn_rdata;
    logic        bn_go;
    logic [63:0] bn_c_unused;
    assign bn_go = io_req && sel_boner && !bn_sent;
    boner_omnibus_mmio u_boner (
        .aclk(clk), .aresetn(rst_n),
        .s_axi_awaddr(io_addr[7:0]), .s_axi_awvalid(bn_go && io_we), .s_axi_awready(bn_awready),
        .s_axi_wdata(io_addr[2] ? io_wdata[63:32] : io_wdata[31:0]), .s_axi_wstrb(4'hF),
        .s_axi_wvalid(bn_go && io_we), .s_axi_wready(bn_wready),
        .s_axi_bresp(bn_bresp), .s_axi_bvalid(bn_bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(io_addr[7:0]), .s_axi_arvalid(bn_go && !io_we), .s_axi_arready(bn_arready),
        .s_axi_rdata(bn_rdata), .s_axi_rresp(bn_rresp), .s_axi_rvalid(bn_rvalid), .s_axi_rready(1'b1),
        .c_raddr(8'd0), .c_rdata(bn_c_unused),
        // the search engine's clause port: not connected on this die
        /* verilator lint_off PINCONNECTEMPTY */
        .e_req_valid(), .e_req_ready('0), .e_req_addr(), .e_rsp_valid('0), .e_rsp_rdata('0), .e_flush()
        /* verilator lint_on PINCONNECTEMPTY */
    );
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)      bn_sent <= 1'b0;
        else if (io_ack) bn_sent <= 1'b0;
        else if ((bn_awready && bn_wready) || bn_arready) bn_sent <= 1'b1;
    end

    logic       tlb_write;
    logic [1:0] tlb_st;
    assign tlb_write = io_req && io_we && sel_smc && (io_addr[5:3] == 3'd6);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                       tlb_st <= 2'd0;
        else if (!tlb_write || io_ack)    tlb_st <= 2'd0;
        else                              tlb_st <= tlb_st + 2'd1;
    end

    always_comb begin
        if (sel_ext)        io_ack = io_req && ext_ack;
        else if (sel_host)  io_ack = io_req && host_ack;
        else if (sel_boner) io_ack = io_req && bn_sent && (bn_bvalid || bn_rvalid);
        else if (tlb_write) io_ack = (tlb_st == 2'd2);           // done only once every hart has the new entry
        else                io_ack = io_req;
    end
    logic wr;
    assign wr = io_req && io_ack && io_we;

    // ---- registers
    logic [3:0]  msip, smc_mask;
    logic [63:0] mtimecmp [0:3];
    logic [1:0]  smc_hart;
    logic [63:0] smc_count;
    logic        uart_irq, utx_v;
    logic [7:0]  utx_d;
    logic [63:0] uart_rdata, plic_rdata;
    omnibus_uart u_uart (
        .clk(clk), .rst_n(rst_n), .req_i(io_req && io_ack && sel_uart), .we_i(io_we), .wdata_i(io_wdata), .mask_i(io_wstrb),
        .rdata_o(uart_rdata), .irq_o(uart_irq), .tx_valid_o(utx_v), .tx_data_o(utx_d),
        .rx_valid_i(uart_rx_valid), .rx_data_i(uart_rx_data), .rx_ready_o(uart_rx_ready)
    );
    omnibus_plic #(.NSRC(31), .NHART(4)) u_plic (
        .clk(clk), .rst_n(rst_n), .req_i(io_req && io_ack && sel_plic), .we_i(io_we), .off_i({io_addr[25:3], 3'd0}),
        .wdata_i(io_wdata), .mask_i(io_wstrb), .rdata_o(plic_rdata),
        .src_i({21'd0, uart_irq, 9'd0}), .meip_o(plic_m), .seip_o(irq_sext)
    );
    assign irq_soft = msip;
    assign irq_ext  = plic_m | (smc_irq_pending ? smc_mask : 4'd0);
    always_comb for (int i = 0; i < 4; i = i + 1) irq_timer[i] = (mtime >= mtimecmp[i]);

    function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] nw, input logic [7:0] strb);
        for (int b = 0; b < 8; b = b + 1) merge[b*8 +: 8] = strb[b] ? nw[b*8 +: 8] : old[b*8 +: 8];
    endfunction

    always_comb begin
        io_rdata = 64'd0;
        if (sel_ext)        io_rdata = ext_rdata;
        else if (sel_host)  io_rdata = host_rdata;
        else if (sel_boner) io_rdata = {2{bn_rdata}};
        else if (sel_clint) begin
            if (io_addr[15:4] == 12'd0)
                io_rdata = io_addr[3] ? {31'd0, msip[3], 31'd0, msip[2]} : {31'd0, msip[1], 31'd0, msip[0]};
            else if (io_addr[15:5] == 11'h200) io_rdata = mtimecmp[io_addr[4:3]];
            else if (io_addr[15:3] == 13'h17FF) io_rdata = mtime;
        end else if (sel_uart) begin
            io_rdata = (io_addr[11:3] == 9'd0) ? uart_rdata : 64'd0;
        end else if (sel_plic) begin
            io_rdata = plic_rdata;
        end else if (sel_smc) begin
            case (io_addr[5:3])
                3'd0: io_rdata = {54'd0, smc_hart, 7'd0, smc_irq_pending};
                3'd1: io_rdata = smc_fault_gpa;
                3'd2: io_rdata = smc_count;
                3'd3: io_rdata = {60'd0, smc_mask};
                3'd4: io_rdata = {12'd0, cfg_gva};
                3'd5: io_rdata = {12'd0, cfg_hpa};
                default: io_rdata = 64'd0;
            endcase
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            msip <= 4'd0; mtime <= 64'd0; smc_mask <= 4'd0; smc_hart <= 2'd0; smc_count <= 64'd0;
            smc_irq_pending <= 1'b0; smc_fault_gpa <= 64'd0;
            tlb_we <= 1'b0; tlb_slot <= 4'd0; cfg_gva <= 52'd0; cfg_hpa <= 52'd0; cfg_jit <= 1'b0; cfg_valid <= 1'b0;
            uart_tx_valid <= 1'b0; uart_tx_data <= 8'd0; 
            finish_valid <= 1'b0; finish_code <= 32'd0;
            for (int i = 0; i < 4; i = i + 1) mtimecmp[i] <= 64'hFFFF_FFFF_FFFF_FFFF;
        end else begin
            mtime         <= mtime + 64'd1;
            tlb_we        <= tlb_write && (tlb_st == 2'd0);
            if (tlb_write && tlb_st == 2'd0) begin
                tlb_slot <= io_wdata[3:0]; cfg_jit <= io_wdata[8]; cfg_valid <= io_wdata[9];
            end
            uart_tx_valid <= utx_v;
            uart_tx_data  <= utx_d;
            if (wr && sel_fin) begin finish_valid <= 1'b1; finish_code <= io_wdata[31:0]; end
            if (wr && sel_clint) begin
                if (io_addr[15:4] == 12'd0) begin
                    if (io_wstrb[0]) msip[{io_addr[3], 1'b0}] <= io_wdata[0];
                    if (io_wstrb[4]) msip[{io_addr[3], 1'b1}] <= io_wdata[32];
                end else if (io_addr[15:5] == 11'h200) begin
                    mtimecmp[io_addr[4:3]] <= merge(mtimecmp[io_addr[4:3]], io_wdata, io_wstrb);
                end else if (io_addr[15:3] == 13'h17FF) mtime <= merge(mtime, io_wdata, io_wstrb);
            end
            if (wr && sel_smc) begin
                case (io_addr[5:3])
                    3'd0: if (io_wdata[0]) smc_irq_pending <= 1'b0;
                    3'd3: smc_mask <= io_wdata[3:0];
                    3'd4: cfg_gva  <= io_wdata[51:0];
                    3'd5: cfg_hpa  <= io_wdata[51:0];
                    default: ;
                endcase
            end
            for (int i = 0; i < 4; i = i + 1)
                if (core_smc[i]) begin
                    smc_irq_pending <= 1'b1; smc_hart <= 2'(i);
                    smc_fault_gpa <= core_smc_gpa[i*64 +: 64];
                end
            if (core_smc != 4'd0)
                smc_count <= smc_count + {61'd0, 3'({2'd0, core_smc[0]} + {2'd0, core_smc[1]} + {2'd0, core_smc[2]} + {2'd0, core_smc[3]})};
        end
    end
endmodule
