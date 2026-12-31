`timescale 1ns/1ps
// Asset DMA into L1 scratchpad SRAM. Formats (CMD_IGDC_DECODE flags[1:0]):
//   0  raw      copy 64-bit words unchanged
//   1  RLE      a word whose top byte is 0x01 is a run {0x01, count[15:0], value[39:0]};
//               every other word is a literal
//   2  IGDC v2  a BriansDB archive with its "stored" flag set: 22-byte header, flag byte,
//               then the payload from byte 23. Archives with a coded payload need the
//               software decoder and raise err.
module igdc_dma_decoder (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        start,
    input  logic [1:0]  mode,
    input  logic [63:0] src_addr,
    input  logic [31:0] dst_sram_offset,   // bytes, 8-byte aligned
    input  logic [23:0] comp_byte_len,
    output logic        done,
    output logic        err,               // one-cycle pulse, together with done

    output logic        dma_rd_req,
    output logic [63:0] dma_rd_addr,
    input  logic        dma_rd_valid,
    input  logic [63:0] dma_rd_data,

    output logic        sram_we,
    output logic [17:0] sram_waddr,
    output logic [63:0] sram_wdata
);
    typedef enum logic [2:0] { IDLE, FETCH, WAIT_DMA, EMIT_RLE, TAIL, FINISH } state_t;
    state_t state;
    logic [1:0]  fmt;
    logic [63:0] cur_src, rle_val, prev_w;
    logic [23:0] bytes_rem;
    logic [18:0] wr_ptr;            // bit 18 set = past the end of SRAM
    logic [15:0] rle_cnt;
    logic [1:0]  hdr_idx;           // 0..2 header words, 3 = payload
    logic [47:0] size_rest;
    logic [23:0] out_rem;           // IGDC payload bytes still to write
    logic        bad;

    function automatic logic [63:0] keep_bytes(input logic [63:0] w, input logic [23:0] n);
        return (n >= 24'd8) ? w : (w & ((64'd1 << {n[2:0], 3'b000}) - 64'd1));
    endfunction

    task automatic put(input logic [63:0] w);
        if (wr_ptr[18]) begin bad <= 1'b1; state <= FINISH; end
        else begin
            sram_we <= 1'b1; sram_waddr <= wr_ptr[17:0]; sram_wdata <= w; wr_ptr <= wr_ptr + 19'd1;
        end
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; done <= 0; err <= 0; dma_rd_req <= 0; dma_rd_addr <= 0; sram_we <= 0; sram_waddr <= 0; sram_wdata <= 0;
            cur_src <= 0; bytes_rem <= 0; wr_ptr <= 0; rle_cnt <= 0; rle_val <= 0; fmt <= 0; prev_w <= 0; hdr_idx <= 0;
            size_rest <= 0; out_rem <= 0; bad <= 0;
        end else begin
            done <= 0; err <= 0; dma_rd_req <= 0; sram_we <= 0;
            case (state)
                IDLE: if (start) begin
                    fmt <= mode; cur_src <= src_addr; bytes_rem <= comp_byte_len; hdr_idx <= 2'd0;
                    wr_ptr <= {1'b0, dst_sram_offset[20:3]};
                    bad    <= (dst_sram_offset[31:21] != '0) || (dst_sram_offset[2:0] != '0) || (mode == 2'd3) ||
                              (mode == 2'd2 && comp_byte_len < 24'd23);
                    state  <= FETCH;
                end
                FETCH: if (bad) state <= FINISH;
                    else if (bytes_rem == 24'd0) begin
                        bad   <= (fmt == 2'd2) && (out_rem != 24'd0);   // truncated archive
                        state <= FINISH;
                    end else begin dma_rd_req <= 1'b1; dma_rd_addr <= cur_src; state <= WAIT_DMA; end
                WAIT_DMA: if (dma_rd_valid) begin
                    cur_src   <= cur_src + 64'd8;
                    bytes_rem <= (bytes_rem >= 24'd8) ? (bytes_rem - 24'd8) : 24'd0;
                    prev_w    <= dma_rd_data;
                    state     <= FETCH;
                    if (fmt == 2'd2) begin
                        if (hdr_idx != 2'd3) hdr_idx <= hdr_idx + 2'd1;
                        case (hdr_idx)
                            2'd0: begin
                                size_rest <= {32'd0, dma_rd_data[63:48]};
                                if (dma_rd_data[39:0] != 40'h02_4344_4749) begin bad <= 1'b1; state <= FINISH; end // "IGDC", version 2
                            end
                            2'd1: begin
                                out_rem <= {dma_rd_data[7:0], size_rest[15:0]};
                                if (dma_rd_data[47:8] != 40'd0) begin bad <= 1'b1; state <= FINISH; end            // over 16 MiB
                            end
                            2'd2: begin
                                if (!dma_rd_data[48]) begin bad <= 1'b1; state <= FINISH; end                      // coded payload
                                else if (out_rem == 24'd0) state <= FINISH;
                                else if (out_rem == 24'd1) state <= TAIL;
                            end
                            default: begin
                                put(keep_bytes({dma_rd_data[55:0], prev_w[63:56]}, out_rem));
                                if (out_rem <= 24'd8) begin out_rem <= 24'd0; state <= FINISH; end
                                else begin
                                    out_rem <= out_rem - 24'd8;
                                    if (out_rem == 24'd9) state <= TAIL;
                                end
                            end
                        endcase
                    end else if (fmt == 2'd1 && dma_rd_data[63:56] == 8'h01) begin
                        rle_cnt <= dma_rd_data[55:40]; rle_val <= {24'd0, dma_rd_data[39:0]}; state <= EMIT_RLE;
                    end else put(keep_bytes(dma_rd_data, bytes_rem));
                end
                EMIT_RLE: if (rle_cnt == 16'd0) state <= FETCH;
                    else begin rle_cnt <= rle_cnt - 16'd1; put(rle_val); end
                TAIL: begin out_rem <= 24'd0; state <= FINISH; put({56'd0, prev_w[63:56]}); end   // last single byte
                FINISH: begin done <= 1'b1; err <= bad; state <= IDLE; end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
