`timescale 1ns/1ps
// Stereo 16-bit PCM audio: DMA ring -> FIFO -> I2S, plus one HDMI audio sample packet per
// frame, queued and sent only while video is blanking.
// Ring words hold two frames each: {R1, L1, R0, L0}, 16 bits per sample.
// I2S: 16 bits per channel, MSB first, left on LRCLK low, data one BCLK after LRCLK changes.
// BCLK half-period = aud_clk_div clocks (0 means 8), so one frame takes 64 * div clocks.
module bwgf_av_dma_engine (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        aud_enable,
    input  logic        aud_reset,
    input  logic [7:0]  aud_clk_div,
    input  logic [63:0] aud_ring_base,
    input  logic [31:0] aud_ring_size,      // 64-bit words, power of two
    input  logic [31:0] aud_ring_tail,
    output logic [31:0] aud_ring_head,
    output logic [31:0] aud_sample_cnt,
    output logic        aud_underrun_irq,

    output logic        aud_dma_req,
    output logic [63:0] aud_dma_addr,
    input  logic        aud_dma_ready,
    input  logic        aud_dma_valid,
    input  logic [63:0] aud_dma_data,

    input  logic        hdmi_de,
    output logic        hdmi_aud_pkt_valid,
    output logic [31:0] hdmi_aud_pkt_data,  // {R, L}

    output logic        i2s_bclk,
    output logic        i2s_lrclk,
    output logic        i2s_sdata
);
    logic [63:0] fifo [0:7];
    logic [2:0]  wr_ptr, rd_ptr;
    logic [3:0]  fifo_count;
    logic        inflight, half_sel, started;
    logic [31:0] pq [0:15];
    logic [3:0]  pq_w, pq_r;
    logic [4:0]  pq_n;
    logic [7:0]  div_cnt;
    logic [4:0]  bit_cnt;
    logic [31:0] shift_reg;

    wire         ring_empty = (aud_ring_head == aud_ring_tail);
    wire [7:0]   eff_div    = (aud_clk_div == 8'd0) ? 8'd8 : aud_clk_div;
    wire         tick       = aud_enable && (div_cnt + 8'd1 >= eff_div);
    wire         bit_edge   = tick && i2s_bclk;                      // BCLK falling edge
    wire         frame_go   = bit_edge && (bit_cnt == 5'd31);
    wire         take       = frame_go && (fifo_count != 4'd0);
    wire         fifo_pop   = take && half_sel;
    wire         fifo_push  = aud_dma_valid && inflight;
    wire [31:0]  pcm        = half_sel ? fifo[rd_ptr][63:32] : fifo[rd_ptr][31:0];
    wire [31:0]  frame_bits = take ? {pcm[15:0], pcm[31:16]} : 32'd0; // left first
    wire         pq_pop     = aud_enable && (pq_n != 5'd0) && !hdmi_de;
    wire         pq_push    = take && (pq_n != 5'd16);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aud_ring_head <= 0; aud_sample_cnt <= 0; aud_underrun_irq <= 0; aud_dma_req <= 0; aud_dma_addr <= 0;
            wr_ptr <= 0; rd_ptr <= 0; fifo_count <= 0; inflight <= 0; half_sel <= 0; started <= 0; pq_w <= 0; pq_r <= 0; pq_n <= 0;
            div_cnt <= 0; bit_cnt <= 5'd31; shift_reg <= 0; hdmi_aud_pkt_valid <= 0; hdmi_aud_pkt_data <= 0; i2s_bclk <= 0; i2s_lrclk <= 0; i2s_sdata <= 0;
        end else if (aud_reset) begin
            aud_ring_head <= 0; aud_sample_cnt <= 0; aud_underrun_irq <= 0; aud_dma_req <= 0;
            wr_ptr <= 0; rd_ptr <= 0; fifo_count <= 0; inflight <= 0; half_sel <= 0; started <= 0; pq_w <= 0; pq_r <= 0; pq_n <= 0;
            div_cnt <= 0; bit_cnt <= 5'd31; shift_reg <= 0; hdmi_aud_pkt_valid <= 0; i2s_bclk <= 0; i2s_lrclk <= 0; i2s_sdata <= 0;
        end else begin
            aud_dma_req <= 0; aud_underrun_irq <= 0; hdmi_aud_pkt_valid <= 0;

            // DMA read-ahead. A read already in flight is always accepted, even after a disable.
            if (aud_enable && aud_dma_ready && !inflight && !ring_empty && (aud_ring_size != 32'd0) && (fifo_count < 4'd7)) begin
                aud_dma_req  <= 1'b1; inflight <= 1'b1;
                aud_dma_addr <= aud_ring_base + ({32'd0, (aud_ring_head & (aud_ring_size - 32'd1))} << 3);
            end
            if (fifo_push) begin
                fifo[wr_ptr] <= aud_dma_data; wr_ptr <= wr_ptr + 3'd1; aud_ring_head <= aud_ring_head + 32'd1; inflight <= 1'b0;
            end
            if (fifo_pop) rd_ptr <= rd_ptr + 3'd1;
            fifo_count <= fifo_count + 4'(fifo_push) - 4'(fifo_pop);

            // Bit clock and I2S shift-out
            if (aud_enable) div_cnt <= tick ? 8'd0 : (div_cnt + 8'd1);
            if (tick) i2s_bclk <= ~i2s_bclk;
            if (bit_edge) begin
                bit_cnt   <= bit_cnt + 5'd1;
                i2s_sdata <= frame_go ? frame_bits[31] : shift_reg[31];
                shift_reg <= frame_go ? {frame_bits[30:0], 1'b0} : {shift_reg[30:0], 1'b0};
                i2s_lrclk <= (bit_cnt + 5'd1 >= 5'd15) && (bit_cnt + 5'd1 <= 5'd30);
            end
            if (take) begin
                aud_sample_cnt <= aud_sample_cnt + 32'd1; half_sel <= ~half_sel; started <= 1'b1;
                if (pq_push) begin pq[pq_w] <= pcm; pq_w <= pq_w + 4'd1; end
            end else if (frame_go && started && !ring_empty) aud_underrun_irq <= 1'b1;

            // HDMI audio packets, blanking only
            if (pq_pop) begin hdmi_aud_pkt_valid <= 1'b1; hdmi_aud_pkt_data <= pq[pq_r]; pq_r <= pq_r + 4'd1; end
            pq_n <= pq_n + 5'(pq_push) - 5'(pq_pop);
        end
    end
endmodule
