`timescale 1ns/1ps
// Display scanout: framebuffer DMA -> pixel FIFO -> video timing -> three TMDS lanes.
// The link is DVI-style TMDS (video data and control periods). One pixel per clk.
// Base address and dimensions are latched at the start of vertical blanking, so a page
// flip never tears. Pixels are read ahead into a FIFO during blanking; if memory cannot
// keep up, the rest of the frame is black, underrun_count goes up, and the next frame
// starts clean.
module bwgf_hdmi_phy (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        enable,
    input  logic [63:0] fb_base_addr,
    input  logic [15:0] fb_width,
    input  logic [15:0] fb_height,
    input  logic [23:0] h_timing,      // {back porch, sync, front porch} in pixels
    input  logic [23:0] v_timing,      // {back porch, sync, front porch} in lines

    output logic        scan_flush,    // discard reads still in flight
    output logic        scan_rd_req,
    output logic [63:0] scan_rd_addr,
    input  logic        scan_rd_ready,
    input  logic        scan_rd_valid,
    input  logic [63:0] scan_rd_data,

    output logic        hsync,
    output logic        vsync,
    output logic        de,
    output logic        vsync_irq,     // pulse at the start of vertical blanking
    output logic [31:0] frame_count,
    output logic [31:0] underrun_count,

    // 10-bit TMDS symbols (Ch0 = Blue + H/V sync, Ch1 = Green, Ch2 = Red), bit 0 first
    output logic [9:0]  tmds_ch0,
    output logic [9:0]  tmds_ch1,
    output logic [9:0]  tmds_ch2
);
    logic [15:0] h_cnt, v_cnt, w, h;
    logic        running, starved, half;
    logic [63:0] rd_ptr_addr;
    logic [31:0] words_left;

    logic [63:0] fifo [0:15];
    logic [3:0]  wp, rp;
    logic [4:0]  level, inflight;

    wire        active_en = enable && (fb_width != 16'd0) && (fb_height != 16'd0);
    wire [15:0] h_total = w + {8'd0, h_timing[7:0]} + {8'd0, h_timing[15:8]} + {8'd0, h_timing[23:16]};
    wire [15:0] v_total = h + {8'd0, v_timing[7:0]} + {8'd0, v_timing[15:8]} + {8'd0, v_timing[23:16]};
    wire        in_active = (h_cnt < w) && (v_cnt < h);
    wire        h_s = (h_cnt >= w + {8'd0, h_timing[7:0]}) && (h_cnt < w + {8'd0, h_timing[7:0]} + {8'd0, h_timing[15:8]});
    wire        v_s = (v_cnt >= h + {8'd0, v_timing[7:0]}) && (v_cnt < h + {8'd0, v_timing[7:0]} + {8'd0, v_timing[15:8]});
    wire        have_px = (level != 5'd0) && !starved;
    wire [31:0] cur_px  = !have_px ? 32'd0 : (half ? fifo[rp][63:32] : fifo[rp][31:0]);
    wire        last_px = (h_cnt == w - 16'd1) && (v_cnt == h - 16'd1);
    wire        pop     = in_active && have_px && (half || last_px);
    wire        end_line  = (h_cnt + 16'd1 >= h_total);
    wire        vblank_go = end_line && (v_cnt + 16'd1 == h);   // next cycle is the first blank line

    // 8b/10b TMDS encoder with DC balancing
    function automatic [15:0] tmds_encode_byte(
        input logic [7:0] din, input logic [1:0] ctrl, input logic disp_en, input logic signed [5:0] disp_in);
        automatic logic [3:0] n1_d = 4'd0;
        automatic logic       use_xnor;
        automatic logic [8:0] q_m;
        automatic logic [3:0] n1_qm = 4'd0;
        automatic logic signed [5:0] diff_qm, disp_out;
        automatic logic [9:0] tmds_out;
        for (int i = 0; i < 8; i++) n1_d = n1_d + {3'd0, din[i]};
        use_xnor = (n1_d > 4'd4) || ((n1_d == 4'd4) && (din[0] == 1'b0));
        q_m[0] = din[0];
        for (int i = 1; i < 8; i++) q_m[i] = use_xnor ? ~(q_m[i-1] ^ din[i]) : (q_m[i-1] ^ din[i]);
        q_m[8] = ~use_xnor;
        for (int i = 0; i < 8; i++) n1_qm = n1_qm + {3'd0, q_m[i]};
        diff_qm = 6'sd2 * $signed({2'd0, n1_qm}) - 6'sd8;
        if (!disp_en) begin
            disp_out = 6'sd0;
            case (ctrl)
                2'b00:   tmds_out = 10'b1101010100;
                2'b01:   tmds_out = 10'b0010101011;
                2'b10:   tmds_out = 10'b0101010100;
                default: tmds_out = 10'b1010101011;
            endcase
        end else if ((disp_in == 6'sd0) || (n1_qm == 4'd4)) begin
            tmds_out = {~q_m[8], q_m[8], q_m[8] ? q_m[7:0] : ~q_m[7:0]};
            disp_out = q_m[8] ? (disp_in + diff_qm) : (disp_in - diff_qm);
        end else if (((disp_in > 6'sd0) && (n1_qm > 4'd4)) || ((disp_in < 6'sd0) && (n1_qm < 4'd4))) begin
            tmds_out = {1'b1, q_m[8], ~q_m[7:0]};
            disp_out = disp_in + (q_m[8] ? 6'sd2 : 6'sd0) - diff_qm;
        end else begin
            tmds_out = {1'b0, q_m[8], q_m[7:0]};
            disp_out = disp_in - (q_m[8] ? 6'sd0 : 6'sd2) + diff_qm;
        end
        return {disp_out, tmds_out};
    endfunction

    logic signed [5:0] disp_b, disp_g, disp_r;
    logic [15:0] enc_b, enc_g, enc_r;
    always_comb begin
        enc_b = tmds_encode_byte(cur_px[23:16], {v_s, h_s}, in_active, disp_b);
        enc_g = tmds_encode_byte(cur_px[15:8],  2'b00,      in_active, disp_g);
        enc_r = tmds_encode_byte(cur_px[7:0],   2'b00,      in_active, disp_r);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            h_cnt <= 0; v_cnt <= 0; w <= 0; h <= 0; running <= 0; starved <= 0; half <= 0; rd_ptr_addr <= 0; words_left <= 0;
            wp <= 0; rp <= 0; level <= 0; inflight <= 0; scan_flush <= 0; scan_rd_req <= 0; scan_rd_addr <= 0;
            hsync <= 0; vsync <= 0; de <= 0; vsync_irq <= 0; frame_count <= 0; underrun_count <= 0;
            disp_b <= 0; disp_g <= 0; disp_r <= 0;
            tmds_ch0 <= 10'b1101010100; tmds_ch1 <= 10'b1101010100; tmds_ch2 <= 10'b1101010100;
        end else begin
            scan_rd_req <= 1'b0; vsync_irq <= 1'b0; scan_flush <= 1'b0;
            if (!active_en) begin
                running <= 0; hsync <= 0; vsync <= 0; de <= 0; disp_b <= 0; disp_g <= 0; disp_r <= 0;
                scan_flush <= running; level <= 0; inflight <= 0; words_left <= 0;
                tmds_ch0 <= 10'b1101010100; tmds_ch1 <= 10'b1101010100; tmds_ch2 <= 10'b1101010100;
            end else begin
                if (running) begin
                    hsync <= h_s; vsync <= v_s; de <= in_active;
                    {disp_b, tmds_ch0} <= enc_b; {disp_g, tmds_ch1} <= enc_g; {disp_r, tmds_ch2} <= enc_r;
                    if (in_active) begin
                        if (have_px) half <= ~half;
                        else if (!starved) begin starved <= 1'b1; underrun_count <= underrun_count + 32'd1; end
                    end
                    if (end_line) begin
                        h_cnt <= 16'd0;
                        v_cnt <= (v_cnt + 16'd1 >= v_total) ? 16'd0 : (v_cnt + 16'd1);
                    end else h_cnt <= h_cnt + 16'd1;
                end

                // Read-ahead
                if (scan_rd_valid) begin fifo[wp] <= scan_rd_data; wp <= wp + 4'd1; end
                if (pop) rp <= rp + 4'd1;
                level <= level + 5'(scan_rd_valid) - 5'(pop);
                if (scan_rd_ready && !scan_rd_req && (words_left != 32'd0) && (level + inflight < 5'd15)) begin
                    scan_rd_req <= 1'b1; scan_rd_addr <= rd_ptr_addr; rd_ptr_addr <= rd_ptr_addr + 64'd8; words_left <= words_left - 32'd1;
                    inflight <= inflight + 5'd1 - 5'(scan_rd_valid);
                end else inflight <= inflight - 5'(scan_rd_valid);

                // Start of vertical blanking (also how scanout starts): latch the next frame
                if (!running || vblank_go) begin
                    running <= 1'b1; h_cnt <= 16'd0; v_cnt <= fb_height; w <= fb_width; h <= fb_height;
                    rd_ptr_addr <= {fb_base_addr[63:3], 3'b000};
                    words_left  <= (({16'd0, fb_width} * {16'd0, fb_height}) + 32'd1) >> 1;
                    wp <= 0; rp <= 0; level <= 0; inflight <= 0; half <= 0; starved <= 0; scan_flush <= 1'b1; scan_rd_req <= 1'b0;
                    if (running) begin vsync_irq <= 1'b1; frame_count <= frame_count + 32'd1; end
                end
            end
        end
    end
endmodule
