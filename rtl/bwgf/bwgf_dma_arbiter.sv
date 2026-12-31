`timescale 1ns/1ps
// Read-DMA arbiter: four clients share one in-order 64-bit read port.
//
// Client protocol: pulse c_req for one cycle with c_addr while c_ready is high.
// Port protocol:   m_req is a one-cycle pulse per read. The memory must accept every
//                  pulse and answer in order with m_valid/m_data after any latency
//                  (zero included). At most MAX_OUT reads are ever outstanding.
// flush[i] forgets client i's queued read and discards its answers still in flight.
module bwgf_dma_arbiter #(
    parameter int LOG2_OUT = 3
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [3:0]  flush,
    input  logic [3:0]  c_req,
    input  logic [63:0] c_addr [0:3],   // index 0 has the highest priority
    output logic [3:0]  c_ready,
    output logic [3:0]  c_valid,
    output logic        m_req,
    output logic [63:0] m_addr,
    input  logic        m_valid
);
    localparam int MAX_OUT = 1 << LOG2_OUT;

    logic [3:0]          pend;
    logic [63:0]         pend_addr [0:3];
    logic [1:0]          tag  [0:MAX_OUT-1];
    logic [MAX_OUT-1:0]  drop;
    logic [LOG2_OUT-1:0] wp, rp;
    logic [LOG2_OUT:0]   used;

    logic       sel_v;
    logic [1:0] sel;
    always_comb begin
        sel_v = 1'b0; sel = 2'd0;
        for (int i = 3; i >= 0; i--) if (pend[i] && !flush[i]) begin sel_v = 1'b1; sel = 2'(i); end
        if (used == (LOG2_OUT+1)'(MAX_OUT)) sel_v = 1'b0;
    end

    wire pop = m_valid && (used != '0);
    always_comb begin
        c_valid = 4'd0;
        if (pop && !drop[rp]) c_valid[tag[rp]] = 1'b1;
        for (int i = 0; i < 4; i++) c_ready[i] = !c_req[i] && (!pend[i] || (sel_v && sel == 2'(i)));   // up to one read per client every 2 clocks
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pend <= '0; drop <= '0; wp <= '0; rp <= '0; used <= '0; m_req <= 1'b0; m_addr <= '0;
        end else begin
            m_req <= 1'b0;
            for (int i = 0; i < MAX_OUT; i++) if (flush[tag[i]]) drop[i] <= 1'b1;
            if (sel_v) begin
                m_req  <= 1'b1; m_addr <= pend_addr[sel]; pend[sel] <= 1'b0;
                tag[wp] <= sel; drop[wp] <= 1'b0; wp <= wp + 1'b1;
            end
            if (pop) rp <= rp + 1'b1;
            used <= used + (LOG2_OUT+1)'(sel_v) - (LOG2_OUT+1)'(pop);
            for (int i = 0; i < 4; i++) begin
                if (flush[i]) pend[i] <= 1'b0;
                else if (c_req[i]) begin pend[i] <= 1'b1; pend_addr[i] <= c_addr[i]; end
            end
        end
    end
endmodule
