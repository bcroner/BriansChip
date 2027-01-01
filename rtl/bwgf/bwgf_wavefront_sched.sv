`timescale 1ns/1ps

module bwgf_wavefront_sched #(
    parameter int NUM_CORES = 8
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        icache_we,
    input  logic [9:0]  icache_waddr,
    input  logic [63:0] icache_wdata,

    input  logic        dispatch_start,
    input  logic [9:0]  entry_pc,
    input  logic [3:0]  wave_count,
    input  logic        compute,         // run one core per invocation of a grid instead of wave_count waves
    input  logic [15:0] grid_x,
    input  logic [15:0] grid_y,
    input  logic [15:0] grid_z,
    output logic        all_done,
    output logic        any_fault,       // one-cycle pulse when a dispatch or span ends with a fault
    output logic [7:0]  active_mask,
    output logic [127:0] core0_v254,

    input  logic [15:0] render_w,
    input  logic [15:0] win_x,
    input  logic [15:0] win_y,
    input  logic [15:0] fb_width,
    input  logic [15:0] fb_height,

    input  logic        tile_disp_req,
    input  logic [9:0]  tile_entry_pc,
    input  logic [15:0] tile_base_x,
    input  logic [15:0] tile_base_y,
    input  logic [63:0] tile_lane_uv [0:7],
    input  logic [31:0] tile_lane_vcol [0:7],
    output logic        tile_disp_done,
    output logic [31:0] tile_lane_rgba [0:7],

    output logic        sram_req,
    output logic        sram_we,
    output logic [17:0] sram_addr,
    output logic [63:0] sram_wdata,
    input  logic [63:0] sram_rdata
);

    logic [7:0]  core_start, core_done, core_done_mask, core_fault;
    logic [7:0]  core_sram_req, core_sram_we, core_sram_grant;
    logic [17:0] core_sram_addr [0:NUM_CORES-1];
    logic [63:0] core_sram_wdata [0:NUM_CORES-1];
    logic [127:0] core_out_v254 [0:NUM_CORES-1];

    logic        busy, tile_disp_busy;
    logic [3:0]  waves_rem;
    logic [9:0]  latched_pc;
    logic        grant_valid, prev_grant_valid;
    logic [2:0]  grant_idx, prev_grant_idx;
    logic [7:0]  core_lock, core_at_barrier;
    logic        lock_valid;
    logic [2:0]  lock_idx;
    wire         locked = lock_valid && core_lock[lock_idx];

    logic        compute_r;
    logic [15:0] cx, cy, cz, nx, ny, nz;           // first invocation of the running wave, and the grid
    // The cores a wave starting at x uses; the last wave of a row can be short
    function automatic logic [7:0] lanes_from(input logic [15:0] x, input logic [15:0] n);
        automatic logic [15:0] left = n - x;
        return (left >= 16'd8) ? 8'hFF : 8'((9'd1 << left[2:0]) - 9'd1);
    endfunction

    wire [7:0]   wave_fault_mask = core_fault & (compute_r ? lanes_from(cx, nx) : 8'hFF);   // cores that did not run keep old flags

    // Every core still running has arrived
    wire         barrier_open = &(core_at_barrier | core_done_mask);

    always_comb begin
        grant_valid = 1'b0; grant_idx = 3'd0;
        sram_req = 1'b0; sram_we = 1'b0; sram_addr = 18'd0; sram_wdata = 64'd0;
        for (int i = 0; i < NUM_CORES; i++) begin
            if (!grant_valid && core_sram_req[i] && (!locked || lock_idx == i[2:0])) begin
                grant_valid = 1'b1;
                grant_idx   = i[2:0];
                sram_req    = 1'b1;
                sram_we     = core_sram_we[i];
                sram_addr   = core_sram_addr[i];
                sram_wdata  = core_sram_wdata[i];
            end
        end
        for (int i = 0; i < NUM_CORES; i++) begin
            core_sram_grant[i] = (grant_valid && (grant_idx == i[2:0]) && core_sram_we[i]) ||
                                 (prev_grant_valid && (prev_grant_idx == i[2:0]));
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            prev_grant_valid <= 1'b0;
            prev_grant_idx   <= 3'd0;
            lock_valid       <= 1'b0;
            lock_idx         <= 3'd0;
        end else begin
            if (!locked) begin lock_valid <= grant_valid && core_lock[grant_idx]; lock_idx <= grant_idx; end
            prev_grant_valid <= grant_valid && !sram_we;
            prev_grant_idx   <= grant_idx;
        end
    end

    genvar g;
    generate
        for (g = 0; g < NUM_CORES; g++) begin : gen_cores
            // The tile position is the rasterizer's, so it means nothing to a wave started by a command
            wire [15:0] lane_x = (tile_disp_busy ? tile_base_x : 16'd0) + 16'(g);
            wire [15:0] lane_y = tile_disp_busy ? tile_base_y : 16'd0;
            wire [127:0] init_uv = tile_disp_busy
                ? {64'd0, tile_lane_uv[g]}
                : {64'd0, {10'd0, lane_y[5:0], 16'd0}, {10'd0, lane_x[5:0], 16'd0}};
            wire [127:0] init_vc = tile_disp_busy ? {96'd0, tile_lane_vcol[g]} : 128'd0;

            bwgf_shader_core u_core (
                .clk           (clk),
                .rst_n         (rst_n),
                .icache_we     (icache_we),
                .icache_waddr  (icache_waddr),
                .icache_wdata  (icache_wdata),
                .wave_start    (core_start[g]),
                .entry_pc      (latched_pc),
                .init_v250     ((compute_r && !tile_disp_busy) ? {32'd0, 16'd0, cz, 16'd0, cy, 16'd0, cx + 16'(g)}
                                                               : {64'd0, lane_y + win_y, lane_x + win_x, lane_y, lane_x}),
                .render_w      (render_w),
                .fb_width      (fb_width),
                .fb_height     (fb_height),
                .init_v251     (init_uv),
                .init_v252     (init_vc),
                .wave_done     (core_done[g]),
                .wave_fault    (core_fault[g]),
                .sram_req      (core_sram_req[g]),
                .sram_we       (core_sram_we[g]),
                .sram_addr     (core_sram_addr[g]),
                .sram_wdata    (core_sram_wdata[g]),
                .sram_lock     (core_lock[g]),
                .at_barrier    (core_at_barrier[g]),
                .barrier_open  (barrier_open),
                .sram_grant    (core_sram_grant[g]),
                .sram_rdata    (sram_rdata),
                .out_v254      (core_out_v254[g])
            );
            assign tile_lane_rgba[g] = core_out_v254[g][31:0];
        end
    endgenerate

    assign core0_v254  = core_out_v254[0];
    assign active_mask = (busy || tile_disp_busy) ? 8'hFF : 8'h00;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 0; tile_disp_busy <= 0; all_done <= 0; tile_disp_done <= 0;
            any_fault <= 0; waves_rem <= 0; latched_pc <= 0; core_start <= 0; core_done_mask <= 0;
            compute_r <= 0; cx <= 0; cy <= 0; cz <= 0; nx <= 0; ny <= 0; nz <= 0;
        end else begin
            all_done <= 0; tile_disp_done <= 0; core_start <= 0; any_fault <= 0;
            if (tile_disp_req && !busy && !tile_disp_busy) begin
                tile_disp_busy <= 1'b1;
                latched_pc     <= tile_entry_pc;
                core_done_mask <= 8'd0;
                core_start     <= 8'hFF;
            end else if (tile_disp_busy && (core_start == 8'd0)) begin
                core_done_mask <= core_done_mask | core_done;
                if (&(core_done_mask | core_done)) begin
                    tile_disp_busy <= 1'b0;
                    tile_disp_done <= 1'b1;
                    any_fault      <= |core_fault;
                end
            end else if (dispatch_start && !busy) begin
                compute_r <= compute; cx <= 0; cy <= 0; cz <= 0; nx <= grid_x; ny <= grid_y; nz <= grid_z;
                if (compute) begin
                    if (grid_x == 0 || grid_y == 0 || grid_z == 0) all_done <= 1'b1;
                    else begin busy <= 1'b1; latched_pc <= entry_pc; core_start <= lanes_from(16'd0, grid_x); core_done_mask <= ~lanes_from(16'd0, grid_x); end
                end else if (wave_count == 4'd0) all_done <= 1'b1;
                else begin
                    busy <= 1'b1; latched_pc <= entry_pc;
                    waves_rem <= wave_count; core_done_mask <= 8'd0; core_start <= 8'hFF;
                end
            end else if (busy && (core_start == 8'd0)) begin
                core_done_mask <= core_done_mask | core_done;
                if (&(core_done_mask | core_done)) begin          // every core has stopped
                    any_fault <= |wave_fault_mask;
                    if (compute_r) begin
                        automatic logic last_x = (nx - cx) <= 16'd8, last_y = (cy + 16'd1) == ny, last_z = (cz + 16'd1) == nz;
                        automatic logic [15:0] next_x = last_x ? 16'd0 : cx + 16'd8;
                        if ((last_x && last_y && last_z) || (|wave_fault_mask)) begin busy <= 1'b0; all_done <= 1'b1; end
                        else begin
                            cx <= next_x;
                            if (last_x) begin cy <= last_y ? 16'd0 : cy + 16'd1; if (last_y) cz <= cz + 16'd1; end
                            core_start <= lanes_from(next_x, nx); core_done_mask <= ~lanes_from(next_x, nx);
                        end
                    end else if (waves_rem <= 4'd1 || (|core_fault)) begin busy <= 1'b0; all_done <= 1'b1; end
                    else begin waves_rem <= waves_rem - 4'd1; core_done_mask <= 8'd0; core_start <= 8'hFF; end
                end
            end
        end
    end
endmodule
