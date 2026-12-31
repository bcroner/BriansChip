

module boner_dma_2sat (
    input  logic         clk,
    input  logic         rst_n,
    // Control / Descriptor Interface
    input  logic         dma_start,
    input  logic [15:0]  dma_base_addr,
    input  logic [15:0]  dma_edge_count,
    input  logic [4:0]   dma_dst_vreg_base,
    output logic         dma_busy,
    output logic         dma_done,
    output logic [15:0]  edges_streamed,
    // Clause-Table SRAM Read Port (1x 32-bit packed cdopcell edge per cycle)
    output logic         mem_rd_en,
    output logic [15:0]  mem_rd_addr,
    input  logic [31:0]  mem_rd_data,
    // Direct Vector Register File Write Port (8 edges / 256 bits per commit)
    output logic         vreg_wr_en,
    output logic [4:0]   vreg_wr_idx,
    output logic [255:0] vreg_wr_data
);

    typedef enum logic [1:0] { IDLE = 2'd0, FETCH = 2'd1, PACK = 2'd2, DONE = 2'd3 } state_t;
    state_t state;

    logic [15:0]  cur_addr, rem_edges;
    logic [4:0]   cur_vreg;
    logic [2:0]   lane_cnt;
    logic [255:0] pack_buf;

    assign dma_busy    = (state == FETCH) || (state == PACK);
    assign mem_rd_en   = (state == FETCH);
    assign mem_rd_addr = cur_addr;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; cur_addr <= 16'd0; rem_edges <= 16'd0;
            cur_vreg <= 5'd1; lane_cnt <= 3'd0; pack_buf <= 256'd0;
            vreg_wr_en <= 1'b0; vreg_wr_idx <= 5'd0; vreg_wr_data <= 256'd0;
            dma_done <= 1'b0; edges_streamed <= 16'd0;
        end else begin
            vreg_wr_en <= 1'b0;
            dma_done   <= 1'b0;

            case (state)
                IDLE: begin
                    if (dma_start && dma_edge_count == 16'd0) begin
                        edges_streamed <= 16'd0;          // nothing to move: done at once
                        state <= DONE;
                    end else if (dma_start) begin
                        cur_addr <= dma_base_addr; rem_edges <= dma_edge_count;
                        cur_vreg <= (dma_dst_vreg_base == 5'd0) ? 5'd1 : dma_dst_vreg_base;
                        lane_cnt <= 3'd0; pack_buf <= 256'd0; edges_streamed <= 16'd0;
                        state <= FETCH;
                    end
                end
                FETCH: state <= PACK;
                PACK: begin
                    logic [255:0] next_buf;
                    next_buf = pack_buf;
                    next_buf[lane_cnt * 32 +: 32] = mem_rd_data;
                    edges_streamed <= edges_streamed + 16'd1;

                    if (lane_cnt == 3'd7 || rem_edges == 16'd1) begin
                        vreg_wr_en   <= (cur_vreg != 5'd0);
                        vreg_wr_idx  <= cur_vreg;
                        vreg_wr_data <= next_buf;
                        cur_vreg     <= (cur_vreg == 5'd31) ? 5'd1 : (cur_vreg + 5'd1);
                        lane_cnt     <= 3'd0;
                        pack_buf     <= 256'd0;
                    end else begin
                        lane_cnt <= lane_cnt + 3'd1;
                        pack_buf <= next_buf;
                    end

                    if (rem_edges == 16'd1) state <= DONE;
                    else begin cur_addr <= cur_addr + 16'd4; rem_edges <= rem_edges - 16'd1; state <= FETCH; end
                end
                DONE: begin dma_done <= 1'b1; state <= IDLE; end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
