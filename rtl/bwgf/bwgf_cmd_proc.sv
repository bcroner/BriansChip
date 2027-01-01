`timescale 1ns/1ps
// MMIO register file and command-ring processor. Register map and packet formats: docs/PROGRAMMING.md
module bwgf_cmd_proc #(
    parameter int MAX_TARGET_PX = 16384   // pixels held by the on-chip Z / ROP / shadow / reflection buffers
) (
    input logic clk, input logic rst_n,
    input logic mmio_valid, input logic mmio_we, input logic [11:0] mmio_addr,
    input logic [31:0] mmio_wdata, output logic [31:0] mmio_rdata, output logic irq_out,
    output logic soft_rst,                 // one-cycle pulse: resets the ring and all render units
    output logic dma_rd_req, output logic [63:0] dma_rd_addr, input logic dma_rd_valid, input logic [63:0] dma_rd_data,
    // asset DMA
    output logic igdc_start, output logic [1:0] igdc_mode, output logic [63:0] igdc_src_addr, output logic [31:0] igdc_dst_sram, output logic [23:0] igdc_comp_len, input logic igdc_done, input logic igdc_err,
    // discrete differential geometry
    output logic ddg_start, output logic [1:0] ddg_mode, output logic [15:0] ddg_count, output logic [17:0] ddg_arg0, output logic [17:0] ddg_arg1, input logic ddg_done, input logic ddg_err, input logic [15:0] ddg_out_tris,
    // ray tracer
    output logic rt_start, output logic [15:0] rt_width, output logic [15:0] rt_height, output logic [31:0] rt_max_bounces, output logic rt_from_camera, input logic rt_done, input logic [31:0] rt_ray_counter,
    // rasterizer
    output logic rast_start, output logic rast_clear, output logic [2:0] rast_clear_mask, output logic [31:0] rast_clear_rgba,
    output logic [31:0] rast_vert_count, output logic [18:0] rast_inst_ctl, output logic [9:0] rast_shade_pc,
    output logic [17:0] mesh_vbo_addr, output logic [15:0] mesh_tri_count, input logic rast_done,
    // shader cores
    output logic icache_we, output logic [9:0] icache_waddr, output logic [63:0] icache_wdata,
    output logic wave_start, output logic [9:0] wave_entry_pc, output logic [3:0] wave_count, output logic wave_compute, output logic [47:0] wave_grid, input logic [7:0] active_cores, input logic wave_done, input logic wave_fault, input logic [31:0] wave_out_lo,
    // render target and window
    output logic [63:0] fb_base_addr, output logic [15:0] fb_width, output logic [15:0] fb_height,
    output logic [15:0] win_x, output logic [15:0] win_y, output logic [15:0] render_w, output logic [15:0] render_h, input logic fb_idle,
    // display scanout
    output logic scan_enable, output logic [63:0] scan_base, output logic [15:0] scan_width, output logic [15:0] scan_height,
    output logic [23:0] scan_htiming, output logic [23:0] scan_vtiming, input logic vsync_irq, input logic [31:0] frame_count, input logic [31:0] scan_underruns,
    // audio
    output logic aud_enable, output logic aud_reset, output logic [7:0] aud_clk_div,
    output logic [63:0] aud_ring_base, output logic [31:0] aud_ring_size, output logic [31:0] aud_ring_tail,
    input  logic [31:0] aud_ring_head, input  logic [31:0] aud_sample_cnt, input logic aud_underrun_irq
);
    logic [31:0] gpu_ctrl, irq_status, irq_mask, ring_size, ring_head, ring_tail, fence_value, perf_cycles;
    logic [63:0] ring_base, shd_dma_addr, cmd_hdr, cmd_pay0, cmd_pay1, scan_base_r;
    logic [31:0] aud_ctrl, scan_dims_r, igdc_mmio_len;
    logic [63:0] igdc_mmio_src; logic [31:0] igdc_mmio_dst; logic igdc_mmio_pend, igdc_mmio_run;
    logic [9:0]  shd_icache_ptr; logic [10:0] shd_words_rem;
    logic [7:0]  pay_idx;
    logic [7:0]  cores_used;            // cores that have run since the last reset
    logic        win_en; logic [15:0] win_w, win_h;

    typedef enum logic [3:0] { ST_IDLE, ST_FETCH_HDR, ST_WAIT_HDR, ST_FETCH_PAY, ST_WAIT_PAY, ST_DISPATCH, ST_WAIT_UNIT, ST_LOAD_SHD_REQ, ST_LOAD_SHD_WAIT, ST_FENCE } state_t;
    state_t state;

    wire [7:0]  cmd_op = cmd_hdr[63:56], cmd_pay_wds = cmd_hdr[55:48];
    wire [15:0] cmd_flags = cmd_hdr[47:32]; wire [31:0] cmd_imm32 = cmd_hdr[31:0];
    wire        busy = (state != ST_IDLE) || igdc_mmio_pend;
    wire        ring_empty = (ring_head == ring_tail);
    wire [63:0] ring_ptr = ring_base + ({32'd0, (ring_head & (ring_size - 32'd1))} << 3);

    assign soft_rst   = gpu_ctrl[1];
    assign irq_out    = |(irq_status & irq_mask);
    assign aud_enable = aud_ctrl[0]; assign aud_reset = aud_ctrl[1]; assign aud_clk_div = aud_ctrl[15:8];
    assign render_w   = win_en ? win_w : fb_width;
    assign render_h   = win_en ? win_h : fb_height;
    assign scan_enable = gpu_ctrl[2];
    assign scan_base   = (scan_base_r != 64'd0) ? scan_base_r : fb_base_addr;
    assign {scan_height, scan_width} = (scan_dims_r != 32'd0) ? scan_dims_r : {fb_height, fb_width};

    function automatic logic fits(input logic [15:0] w, input logic [15:0] h);
        return (w != 0) && (h != 0) && (({16'd0, w} * {16'd0, h}) <= 32'(MAX_TARGET_PX));
    endfunction

    // Payload words each opcode needs; 8'hFF marks an unknown opcode.
    function automatic logic [7:0] need_words(input logic [7:0] op);
        case (op)
            8'h00, 8'h01, 8'h05, 8'h08, 8'h0A:        return 8'd0;
            8'h02, 8'h03, 8'h04, 8'h06, 8'h07, 8'h0B: return 8'd2;
            8'h09, 8'h0C:                             return 8'd1;
            default:                                  return 8'hFF;
        endcase
    endfunction

    wire unit_done = (cmd_op == 8'h02 && igdc_done) || (cmd_op == 8'h05 && ddg_done) || ((cmd_op == 8'h06 || cmd_op == 8'h0A) && rast_done) ||
                     (cmd_op == 8'h07 && rt_done) || ((cmd_op == 8'h08 || cmd_op == 8'h0C) && wave_done);

    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) perf_cycles <= 32'd0;
        else if (soft_rst) perf_cycles <= 32'd0;
        else if (gpu_ctrl[0]) perf_cycles <= perf_cycles + 32'd1;

    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) cores_used <= 8'd0;
        else if (soft_rst) cores_used <= 8'd0;
        else cores_used <= cores_used | active_cores;

    always_comb begin
        case (mmio_addr)
            12'h000: mmio_rdata = 32'h4257_4701;
            12'h004: mmio_rdata = {28'd0, (irq_status[5] | irq_status[2] | irq_status[1]), ring_empty, busy, ~busy};
            12'h008: mmio_rdata = gpu_ctrl; 12'h00C: mmio_rdata = irq_status; 12'h010: mmio_rdata = irq_mask;
            12'h020: mmio_rdata = ring_base[31:0]; 12'h024: mmio_rdata = ring_base[63:32]; 12'h028: mmio_rdata = ring_size;
            12'h02C: mmio_rdata = ring_head; 12'h030: mmio_rdata = ring_tail; 12'h040: mmio_rdata = fence_value;
            12'h050: mmio_rdata = fb_base_addr[31:0]; 12'h054: mmio_rdata = fb_base_addr[63:32]; 12'h058: mmio_rdata = {fb_height, fb_width};
            12'h060: mmio_rdata = igdc_mmio_src[31:0]; 12'h064: mmio_rdata = igdc_mmio_src[63:32]; 12'h068: mmio_rdata = igdc_mmio_dst;
            12'h06C: mmio_rdata = {igdc_mmio_pend | igdc_mmio_run, igdc_mmio_len[30:0]};
            12'h070: mmio_rdata = perf_cycles; 12'h074: mmio_rdata = rt_ray_counter; 12'h078: mmio_rdata = wave_out_lo; 12'h07C: mmio_rdata = {16'd0, cores_used, active_cores};
            12'h080: mmio_rdata = aud_ring_base[31:0]; 12'h084: mmio_rdata = aud_ring_base[63:32]; 12'h088: mmio_rdata = aud_ring_size;
            12'h08C: mmio_rdata = aud_ring_head; 12'h090: mmio_rdata = aud_ring_tail; 12'h094: mmio_rdata = aud_ctrl; 12'h098: mmio_rdata = aud_sample_cnt;
            12'h09C: mmio_rdata = {16'd0, ddg_out_tris};
            12'h0A0: mmio_rdata = scan_base_r[31:0]; 12'h0A4: mmio_rdata = scan_base_r[63:32]; 12'h0A8: mmio_rdata = scan_dims_r;
            12'h0AC: mmio_rdata = frame_count; 12'h0B0: mmio_rdata = scan_underruns; 12'h0B4: mmio_rdata = 32'(MAX_TARGET_PX);
            12'h0B8: mmio_rdata = {8'd0, scan_htiming}; 12'h0BC: mmio_rdata = {8'd0, scan_vtiming};
            default: mmio_rdata = 32'd0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gpu_ctrl <= 0; irq_status <= 0; irq_mask <= 0; ring_base <= 0; ring_size <= 0; ring_head <= 0; ring_tail <= 0;
            fence_value <= 0; fb_base_addr <= 0; fb_width <= 0; fb_height <= 0; aud_ctrl <= 0; aud_ring_base <= 0; aud_ring_size <= 0; aud_ring_tail <= 0;
            state <= ST_IDLE; dma_rd_req <= 0; dma_rd_addr <= 0; cmd_hdr <= 0; cmd_pay0 <= 0; cmd_pay1 <= 0; pay_idx <= 0;
            igdc_start <= 0; ddg_start <= 0; rt_start <= 0; rast_start <= 0; icache_we <= 0; wave_start <= 0; rast_clear <= 0;
            igdc_mode <= 0; igdc_src_addr <= 0; igdc_dst_sram <= 0; igdc_comp_len <= 0; igdc_mmio_src <= 0; igdc_mmio_dst <= 0; igdc_mmio_len <= 0; igdc_mmio_pend <= 0; igdc_mmio_run <= 0;
            ddg_mode <= 0; ddg_count <= 0; ddg_arg0 <= 0; ddg_arg1 <= 0; rt_width <= 0; rt_height <= 0; rt_max_bounces <= 0; rt_from_camera <= 0;
            rast_clear_mask <= 0; rast_clear_rgba <= 0; rast_vert_count <= 0; rast_inst_ctl <= 0; rast_shade_pc <= 0; mesh_vbo_addr <= 0; mesh_tri_count <= 0;
            icache_waddr <= 0; icache_wdata <= 0; wave_entry_pc <= 0; wave_count <= 0; wave_compute <= 0; wave_grid <= 0; shd_dma_addr <= 0; shd_icache_ptr <= 0; shd_words_rem <= 0;
            win_en <= 0; win_x <= 0; win_y <= 0; win_w <= 0; win_h <= 0;
            scan_base_r <= 0; scan_dims_r <= 0; scan_htiming <= {8'd4, 8'd8, 8'd4}; scan_vtiming <= {8'd2, 8'd2, 8'd2};
        end else begin
            dma_rd_req <= 0; igdc_start <= 0; ddg_start <= 0; rt_start <= 0; rast_start <= 0; icache_we <= 0; wave_start <= 0;
            aud_ctrl[1] <= 1'b0; gpu_ctrl[1] <= 1'b0;

            if (mmio_valid && mmio_we) case (mmio_addr)
                12'h008: gpu_ctrl <= mmio_wdata; 12'h00C: irq_status <= irq_status & ~mmio_wdata; 12'h010: irq_mask <= mmio_wdata;
                12'h020: ring_base[31:0] <= mmio_wdata; 12'h024: ring_base[63:32] <= mmio_wdata; 12'h028: ring_size <= mmio_wdata;
                12'h030: ring_tail <= mmio_wdata; 12'h050: fb_base_addr[31:0] <= mmio_wdata; 12'h054: fb_base_addr[63:32] <= mmio_wdata;
                12'h058: {fb_height, fb_width} <= mmio_wdata;
                12'h060: igdc_mmio_src[31:0] <= mmio_wdata; 12'h064: igdc_mmio_src[63:32] <= mmio_wdata; 12'h068: igdc_mmio_dst <= mmio_wdata;
                12'h06C: begin igdc_mmio_len <= mmio_wdata; if (mmio_wdata[31]) igdc_mmio_pend <= 1'b1; end
                12'h080: aud_ring_base[31:0] <= mmio_wdata; 12'h084: aud_ring_base[63:32] <= mmio_wdata;
                12'h088: aud_ring_size <= mmio_wdata; 12'h090: aud_ring_tail <= mmio_wdata; 12'h094: aud_ctrl <= mmio_wdata;
                12'h0A0: scan_base_r[31:0] <= mmio_wdata; 12'h0A4: scan_base_r[63:32] <= mmio_wdata; 12'h0A8: scan_dims_r <= mmio_wdata;
                12'h0B8: scan_htiming <= mmio_wdata[23:0]; 12'h0BC: scan_vtiming <= mmio_wdata[23:0];
                default: ;
            endcase

            // After the MMIO write so that a new event is never lost to a simultaneous clear
            if (igdc_err) irq_status[1] <= 1; if (wave_fault || ddg_err) irq_status[2] <= 1;
            if (aud_underrun_irq) irq_status[3] <= 1; if (vsync_irq) irq_status[4] <= 1;

            if (soft_rst) begin
                ring_head <= 0; ring_tail <= 0; fence_value <= 0; state <= ST_IDLE; win_en <= 0; win_x <= 0; win_y <= 0;
                igdc_mmio_pend <= 0; igdc_mmio_run <= 0; mesh_tri_count <= 0;
            end else if (gpu_ctrl[0]) case (state)
                ST_IDLE: if (igdc_mmio_pend) begin
                        igdc_mmio_pend <= 0; igdc_mmio_run <= 1; igdc_start <= 1; cmd_hdr[63:56] <= 8'h02;
                        igdc_src_addr <= igdc_mmio_src; igdc_dst_sram <= igdc_mmio_dst; igdc_comp_len <= igdc_mmio_len[23:0]; igdc_mode <= igdc_mmio_len[25:24];
                        state <= ST_WAIT_UNIT;
                    end else if (!ring_empty && ring_size != 0) state <= ST_FETCH_HDR;
                ST_FETCH_HDR: begin dma_rd_req <= 1; dma_rd_addr <= ring_ptr; state <= ST_WAIT_HDR; end
                ST_WAIT_HDR: if (dma_rd_valid) begin
                    cmd_hdr <= dma_rd_data; ring_head <= ring_head + 1; pay_idx <= 0; cmd_pay0 <= 0; cmd_pay1 <= 0;
                    state <= (dma_rd_data[55:48] != 0) ? ST_FETCH_PAY : ST_DISPATCH;
                end
                ST_FETCH_PAY: if (!ring_empty) begin dma_rd_req <= 1; dma_rd_addr <= ring_ptr; state <= ST_WAIT_PAY; end
                ST_WAIT_PAY: if (dma_rd_valid) begin   // words past the second are consumed and ignored
                    if (pay_idx == 0) cmd_pay0 <= dma_rd_data; else if (pay_idx == 1) cmd_pay1 <= dma_rd_data;
                    ring_head <= ring_head + 1; pay_idx <= pay_idx + 1;
                    state <= (pay_idx + 8'd1 == cmd_pay_wds) ? ST_DISPATCH : ST_FETCH_PAY;
                end
                ST_DISPATCH: if (need_words(cmd_op) == 8'hFF || cmd_pay_wds < need_words(cmd_op)) begin
                    irq_status[2] <= 1; state <= ST_IDLE;
                end else case (cmd_op)
                    8'h01: state <= ST_FENCE;
                    8'h02: begin igdc_src_addr <= cmd_pay0; igdc_dst_sram <= cmd_pay1[63:32]; igdc_comp_len <= cmd_pay1[23:0]; igdc_mode <= cmd_flags[1:0]; igdc_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h03: begin
                        shd_dma_addr <= cmd_pay0; shd_words_rem <= cmd_pay1[10:0]; shd_icache_ptr <= cmd_imm32[9:0];
                        if (cmd_pay1 + {54'd0, cmd_imm32[9:0]} > 64'd1024) begin irq_status[2] <= 1; state <= ST_IDLE; end   // past the end of the icache
                        else state <= ST_LOAD_SHD_REQ;
                    end
                    8'h04: begin mesh_vbo_addr <= cmd_pay0[17:0]; mesh_tri_count <= cmd_flags[0] ? ddg_out_tris : cmd_pay1[15:0]; state <= ST_IDLE; end
                    8'h05: if (cmd_flags > 16'd3 || (cmd_flags != 16'd2 && cmd_pay_wds < 8'd2)) begin irq_status[2] <= 1; state <= ST_IDLE; end
                        else begin ddg_mode <= cmd_flags[1:0]; ddg_count <= cmd_imm32[15:0]; ddg_arg0 <= cmd_pay0[17:0]; ddg_arg1 <= cmd_pay1[17:0]; ddg_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h06: if (!fits(render_w, render_h)) begin irq_status[5] <= 1; state <= ST_IDLE; end
                        else begin rast_clear <= 0; rast_vert_count <= cmd_pay0[31:0]; rast_shade_pc <= cmd_pay0[41:32]; rast_inst_ctl <= cmd_pay1[18:0]; rast_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h07: if (!fits(cmd_pay0[15:0], cmd_pay0[31:16])) begin irq_status[5] <= 1; state <= ST_IDLE; end
                        else begin rt_width <= cmd_pay0[15:0]; rt_height <= cmd_pay0[31:16]; rt_max_bounces <= cmd_pay1[31:0]; rt_from_camera <= cmd_flags[0]; rt_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h08: begin wave_entry_pc <= cmd_imm32[9:0]; wave_count <= cmd_flags[3:0]; wave_compute <= 0; wave_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h0C: begin wave_entry_pc <= cmd_imm32[9:0]; wave_grid <= cmd_pay0[47:0]; wave_compute <= 1; wave_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h09: begin {win_h, win_w, win_y, win_x} <= cmd_pay0; win_en <= (cmd_pay0[63:32] != 0); if (cmd_pay0[63:32] == 0) begin win_x <= 0; win_y <= 0; end state <= ST_IDLE; end
                    8'h0A: if (!fits(render_w, render_h)) begin irq_status[5] <= 1; state <= ST_IDLE; end
                        else begin rast_clear <= 1; rast_clear_mask <= cmd_flags[2:0]; rast_clear_rgba <= cmd_imm32; rast_start <= 1; state <= ST_WAIT_UNIT; end
                    8'h0B: begin fb_base_addr <= cmd_pay0; {fb_height, fb_width} <= cmd_pay1[31:0]; state <= ST_IDLE; end
                    default: state <= ST_IDLE;
                endcase
                // A fence means every earlier pixel has reached memory
                ST_FENCE: if (fb_idle) begin fence_value <= cmd_imm32; irq_status[0] <= 1; state <= ST_IDLE; end
                ST_LOAD_SHD_REQ: if (shd_words_rem == 0) state <= ST_IDLE; else begin dma_rd_req <= 1; dma_rd_addr <= shd_dma_addr; state <= ST_LOAD_SHD_WAIT; end
                ST_LOAD_SHD_WAIT: if (dma_rd_valid) begin icache_we <= 1; icache_waddr <= shd_icache_ptr; icache_wdata <= dma_rd_data; shd_icache_ptr <= shd_icache_ptr + 1; shd_dma_addr <= shd_dma_addr + 8; shd_words_rem <= shd_words_rem - 1; state <= ST_LOAD_SHD_REQ; end
                ST_WAIT_UNIT: if (unit_done) begin igdc_mmio_run <= 0; state <= ST_IDLE; end
                default: state <= ST_IDLE;
            endcase
        end
    end
endmodule
