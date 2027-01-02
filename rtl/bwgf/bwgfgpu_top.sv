`timescale 1ns/1ps
// BWGFGPU top level. Bus contract:
//   mmio_*    32-bit registers; writes take effect at the clock edge, reads are combinational
//   dma_rd_*  one 64-bit read per dma_rd_req pulse; memory accepts every pulse (at most 8 are
//             outstanding) and answers in order with dma_rd_valid after any latency
//   fb_wr_*   64-bit writes with byte strobes, held until fb_wr_ready
//   scan_rd_* the screen's own read port (it cannot wait behind other reads): a pulse per read
//             while scan_rd_ready, answers in order; scan_flush drops everything outstanding
module bwgfgpu_top (
    input logic clk, input logic rst_n,
    input logic mmio_valid, input logic mmio_we, input logic [11:0] mmio_addr, input logic [31:0] mmio_wdata, output logic [31:0] mmio_rdata, output logic irq_out,
    output logic dma_rd_req, output logic [63:0] dma_rd_addr, input logic dma_rd_valid, input logic [63:0] dma_rd_data,
    output logic fb_wr_req, output logic [63:0] fb_wr_addr, output logic [63:0] fb_wr_data, output logic [7:0] fb_wr_strb, input logic fb_wr_ready,
    output logic scan_flush, output logic scan_rd_req, output logic [63:0] scan_rd_addr, input logic scan_rd_ready, input logic scan_rd_valid, input logic [63:0] scan_rd_data,
    output logic hdmi_hsync, output logic hdmi_vsync, output logic hdmi_de, output logic hdmi_vsync_irq,
    output logic [9:0] hdmi_tmds_ch0, output logic [9:0] hdmi_tmds_ch1, output logic [9:0] hdmi_tmds_ch2,
    output logic hdmi_aud_pkt_valid, output logic [31:0] hdmi_aud_pkt_data,
    output logic i2s_bclk, output logic i2s_lrclk, output logic i2s_sdata
);
    // Soft reset (GPU_CTRL[1]) covers the render units; display and audio keep running
    logic soft_rst, unit_rst_n;
    always_ff @(posedge clk or negedge rst_n) if (!rst_n) unit_rst_n <= 1'b0; else unit_rst_n <= !soft_rst;

    logic        igdc_start, igdc_done, igdc_err; logic [1:0] igdc_mode; logic [63:0] igdc_src_addr; logic [31:0] igdc_dst_sram; logic [23:0] igdc_comp_len;
    logic        ddg_start, ddg_done, ddg_err; logic [1:0] ddg_mode; logic [15:0] ddg_count, ddg_out_tris; logic [17:0] ddg_arg0, ddg_arg1;
    logic        rt_start, rt_done, rt_from_camera; logic [15:0] rt_width, rt_height; logic [31:0] rt_max_bounces, rt_ray_counter;
    logic        rast_start, rast_done, rast_clear; logic [2:0] rast_clear_mask; logic [31:0] rast_clear_rgba, rast_vert_count; logic [18:0] rast_inst_ctl; logic [9:0] rast_shade_pc;
    logic [17:0] mesh_vbo_addr; logic [15:0] mesh_tri_count;
    logic        icache_we, wave_start, wave_done, wave_fault, shd_bound; logic [9:0] icache_waddr, wave_entry_pc; logic [63:0] icache_wdata; logic [3:0] wave_count; logic wave_compute; logic [47:0] wave_grid; logic [7:0] active_cores; logic [127:0] wave_out_v254;
    logic [63:0] fb_base_addr, scan_base; logic [15:0] fb_width, fb_height, win_x, win_y, render_w, render_h, scan_width, scan_height;
    logic [23:0] scan_htiming, scan_vtiming; logic scan_enable, fb_idle; logic [31:0] frame_count, scan_underruns;
    logic        aud_enable, aud_reset, aud_underrun_irq; logic [7:0] aud_clk_div; logic [63:0] aud_ring_base; logic [31:0] aud_ring_size, aud_ring_tail, aud_ring_head, aud_sample_cnt;
    logic        tile_disp_req, tile_disp_done; logic [15:0] tile_base_x, tile_base_y; logic [31:0] tile_lane_rgba [0:7], tile_lane_vcol [0:7]; logic [63:0] tile_lane_uv [0:7];
    always_ff @(posedge clk or negedge rst_n) if (!rst_n) shd_bound <= 0; else if (icache_we) shd_bound <= 1;

    // ---- Read DMA: 0 unused, 1 audio, 2 assets, 3 command ring ----
    logic [3:0]  c_req, c_ready, c_valid; logic [63:0] c_addr [0:3];
    assign c_req[0] = 1'b0;
    assign c_addr[0] = 64'd0;
    bwgf_dma_arbiter u_dma (
        .clk, .rst_n, .flush({soft_rst | !unit_rst_n, soft_rst | !unit_rst_n, aud_reset, 1'b0}), .c_req, .c_addr, .c_ready, .c_valid,
        .m_req(dma_rd_req), .m_addr(dma_rd_addr), .m_valid(dma_rd_valid)
    );

    // ---- Framebuffer writes ----
    logic rt_fb_req, rast_fb_req, px_ready; logic [63:0] rt_fb_addr, rast_fb_addr; logic [31:0] rt_fb_data, rast_fb_data;
    bwgf_fb_writer u_fbw (
        .clk, .rst_n, .px_req(rt_fb_req | rast_fb_req), .px_addr(rt_fb_req ? rt_fb_addr : rast_fb_addr), .px_data(rt_fb_req ? rt_fb_data : rast_fb_data),
        .px_ready, .idle(fb_idle), .fb_wr_req, .fb_wr_addr, .fb_wr_data, .fb_wr_strb, .fb_wr_ready
    );

    // ---- L1 scratchpad ----
    logic        igdc_we, ddg_we, shd_req, shd_we, rast_req, rast_we, rt_req, rt_we;
    logic [17:0] igdc_wa, ddg_wa, ddg_ra, shd_a, rast_a, rt_a;
    logic [63:0] igdc_wd, ddg_wd, shd_wd, rast_wd, rt_wd, l1_rdata;
    typedef enum logic [1:0] { OWN_DDG, OWN_RT, OWN_RAST } owner_t;
    owner_t owner;                                   // last unit started, drives the idle read address
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) owner <= OWN_DDG; else if (ddg_start) owner <= OWN_DDG; else if (rt_start) owner <= OWN_RT; else if (rast_start) owner <= OWN_RAST;
    bwgf_l1_sram u_l1 (
        .clk,
        .we   (igdc_we | ddg_we | shd_we | rast_we | rt_we),
        .waddr(igdc_we ? igdc_wa : ddg_we ? ddg_wa : shd_we ? shd_a : rast_we ? rast_a : rt_a),
        .wdata(igdc_we ? igdc_wd : ddg_we ? ddg_wd : shd_we ? shd_wd : rast_we ? rast_wd : rt_wd),
        .raddr(shd_req ? shd_a : (owner == OWN_RT) ? rt_a : (owner == OWN_RAST) ? rast_a : ddg_ra),
        .rdata(l1_rdata)
    );

    bwgf_cmd_proc u_cmd_proc (
        .clk, .rst_n, .mmio_valid, .mmio_we, .mmio_addr, .mmio_wdata, .mmio_rdata, .irq_out, .soft_rst,
        .dma_rd_req(c_req[3]), .dma_rd_addr(c_addr[3]), .dma_rd_valid(c_valid[3]), .dma_rd_data,
        .igdc_start, .igdc_mode, .igdc_src_addr, .igdc_dst_sram, .igdc_comp_len, .igdc_done, .igdc_err,
        .ddg_start, .ddg_mode, .ddg_count, .ddg_arg0, .ddg_arg1, .ddg_done, .ddg_err, .ddg_out_tris,
        .rt_start, .rt_width, .rt_height, .rt_max_bounces, .rt_from_camera, .rt_done, .rt_ray_counter,
        .rast_start, .rast_clear, .rast_clear_mask, .rast_clear_rgba, .rast_vert_count, .rast_inst_ctl, .rast_shade_pc, .mesh_vbo_addr, .mesh_tri_count, .rast_done,
        .icache_we, .icache_waddr, .icache_wdata, .wave_start, .wave_entry_pc, .wave_count, .wave_compute, .wave_grid, .active_cores, .wave_done, .wave_fault, .wave_out_lo(wave_out_v254[31:0]),
        .fb_base_addr, .fb_width, .fb_height, .win_x, .win_y, .render_w, .render_h, .fb_idle,
        .scan_enable, .scan_base, .scan_width, .scan_height, .scan_htiming, .scan_vtiming, .vsync_irq(hdmi_vsync_irq), .frame_count, .scan_underruns,
        .aud_enable, .aud_reset, .aud_clk_div, .aud_ring_base, .aud_ring_size, .aud_ring_tail, .aud_ring_head, .aud_sample_cnt, .aud_underrun_irq
    );
    igdc_dma_decoder u_igdc (
        .clk, .rst_n(unit_rst_n), .start(igdc_start), .mode(igdc_mode), .src_addr(igdc_src_addr), .dst_sram_offset(igdc_dst_sram), .comp_byte_len(igdc_comp_len), .done(igdc_done), .err(igdc_err),
        .dma_rd_req(c_req[2]), .dma_rd_addr(c_addr[2]), .dma_rd_valid(c_valid[2]), .dma_rd_data, .sram_we(igdc_we), .sram_waddr(igdc_wa), .sram_wdata(igdc_wd)
    );
    ddg_core u_ddg (
        .clk, .rst_n(unit_rst_n), .start(ddg_start), .mode(ddg_mode), .count(ddg_count), .mesh_vbo_addr, .arg0(ddg_arg0), .arg1(ddg_arg1), .done(ddg_done), .err(ddg_err), .out_tris(ddg_out_tris),
        .sram_raddr(ddg_ra), .sram_rdata(l1_rdata), .sram_we(ddg_we), .sram_waddr(ddg_wa), .sram_wdata(ddg_wd)
    );
    bvh_rt_unit u_rt (
        .clk, .rst_ni(unit_rst_n), .start(rt_start), .width(rt_width), .height(rt_height), .win_x, .win_y, .fb_width, .fb_height, .from_camera(rt_from_camera), .max_bounces(rt_max_bounces),
        .mesh_vbo_addr, .mesh_tri_count, .fb_base(fb_base_addr), .done(rt_done), .ray_counter(rt_ray_counter),
        .sram_req(rt_req), .sram_we(rt_we), .sram_addr(rt_a), .sram_wdata(rt_wd), .sram_rdata(l1_rdata),
        .fb_wr_req(rt_fb_req), .fb_wr_addr(rt_fb_addr), .fb_wr_data(rt_fb_data), .fb_wr_ready(px_ready)
    );
    tile_rasterizer u_raster (
        .clk, .rst_ni(unit_rst_n), .start(rast_start), .clear_op(rast_clear), .clear_mask(rast_clear_mask), .clear_rgba(rast_clear_rgba),
        .vert_count(rast_vert_count), .inst_ctl(rast_inst_ctl), .mesh_vbo_addr, .mesh_tri_count, .fb_base(fb_base_addr), .fb_width, .win_x, .win_y, .render_w, .render_h, .done(rast_done),
        .shader_bound(shd_bound), .tile_disp_req, .tile_base_x, .tile_base_y, .tile_lane_uv, .tile_lane_vcol, .tile_disp_done, .tile_lane_rgba,
        .sram_req(rast_req), .sram_we(rast_we), .sram_addr(rast_a), .sram_wdata(rast_wd), .sram_rdata(l1_rdata),
        .fb_wr_req(rast_fb_req), .fb_wr_addr(rast_fb_addr), .fb_wr_data(rast_fb_data), .fb_wr_ready(px_ready)
    );
    bwgf_wavefront_sched #(.NUM_CORES(8)) u_wave_sched (
        .clk, .rst_n(unit_rst_n), .icache_we, .icache_waddr, .icache_wdata, .dispatch_start(wave_start), .entry_pc(wave_entry_pc), .wave_count,
        .compute(wave_compute), .grid_x(wave_grid[15:0]), .grid_y(wave_grid[31:16]), .grid_z(wave_grid[47:32]),
        .all_done(wave_done), .any_fault(wave_fault), .active_mask(active_cores), .core0_v254(wave_out_v254), .render_w, .win_x, .win_y, .fb_width, .fb_height,
        .tile_disp_req, .tile_entry_pc(rast_shade_pc), .tile_base_x, .tile_base_y, .tile_lane_uv, .tile_lane_vcol, .tile_disp_done, .tile_lane_rgba,
        .sram_req(shd_req), .sram_we(shd_we), .sram_addr(shd_a), .sram_wdata(shd_wd), .sram_rdata(l1_rdata)
    );
    bwgf_hdmi_phy u_hdmi_phy (
        .clk, .rst_n, .enable(scan_enable), .fb_base_addr(scan_base), .fb_width(scan_width), .fb_height(scan_height), .h_timing(scan_htiming), .v_timing(scan_vtiming),
        .scan_flush, .scan_rd_req, .scan_rd_addr, .scan_rd_ready, .scan_rd_valid, .scan_rd_data,
        .hsync(hdmi_hsync), .vsync(hdmi_vsync), .de(hdmi_de), .vsync_irq(hdmi_vsync_irq), .frame_count, .underrun_count(scan_underruns),
        .tmds_ch0(hdmi_tmds_ch0), .tmds_ch1(hdmi_tmds_ch1), .tmds_ch2(hdmi_tmds_ch2)
    );
    bwgf_av_dma_engine u_av_dma (
        .clk, .rst_n, .aud_enable, .aud_reset, .aud_clk_div, .aud_ring_base, .aud_ring_size, .aud_ring_tail, .aud_ring_head, .aud_sample_cnt, .aud_underrun_irq,
        .aud_dma_req(c_req[1]), .aud_dma_addr(c_addr[1]), .aud_dma_ready(c_ready[1]), .aud_dma_valid(c_valid[1]), .aud_dma_data(dma_rd_data),
        .hdmi_de, .hdmi_aud_pkt_valid, .hdmi_aud_pkt_data, .i2s_bclk, .i2s_lrclk, .i2s_sdata
    );
endmodule
