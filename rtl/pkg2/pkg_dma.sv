// A BriansOmnibus die's copy engine: moves 64-byte lines between any two dies'
// memories, one line at a time, while the cores do something else.
//
// Registers, for this die's own cores only, at this die's own global address,
// space 1 (pkg_link_pkg.sv):
//   0x00 SRC   0x08 DST   a local or a global address, 64-byte aligned
//   0x10 LEN   bytes; the last line may be partial
//   0x18 CTRL  write 1 to start; read [0] busy, [1] done, [2] refused (an
//              address that is unaligned or not memory here, or no length)
// Done means that every line has been written at the far end; BriansBonerCores'
// dies answer a write once it is on its way there, and take what follows after it.
module pkg_dma
    import pkg_link_pkg::*;
#(
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h8_0000_0000
)(
    input  logic         clk,
    input  logic         rst_n,
    // registers (one access per cycle of r_req)
    input  logic         r_req,
    input  logic         r_we,
    input  logic [4:3]   r_addr,
    input  logic [63:0]  r_wdata,
    output logic [63:0]  r_rdata,
    // line accesses, held until ack; global = through the links, else this die's memory
    output logic         d_req,
    output logic         d_global,
    output logic         d_we,
    output logic [63:0]  d_addr,
    output logic [511:0] d_wline,
    output logic [63:0]  d_lmask,
    input  logic         d_ack,
    input  logic [511:0] d_rline
);
    typedef enum logic [1:0] { IDLE, READ, WRITE } st_e;
    st_e          st;
    logic [63:0]  src, dst, at, to;
    logic [31:0]  len, left;
    logic         done, refused;
    logic [511:0] buf_q;

    function automatic logic good(input logic [63:0] a);
        return a[5:0] == '0 && (is_global(a) || (a >= RAM_BASE && a < RAM_BASE + RAM_BYTES));
    endfunction

    assign d_req    = st != IDLE;
    assign d_we     = st == WRITE;
    assign d_addr   = d_we ? to : at;
    assign d_global = is_global(d_addr);
    assign d_wline  = buf_q;
    assign d_lmask  = (left < 32'd64) ? (64'd1 << left[5:0]) - 64'd1 : '1;
    always_comb
        case (r_addr)
            2'd0:    r_rdata = src;
            2'd1:    r_rdata = dst;
            2'd2:    r_rdata = 64'(len);
            default: r_rdata = {61'd0, refused, done, st != IDLE};
        endcase
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            st <= IDLE; src <= '0; dst <= '0; len <= '0; at <= '0; to <= '0; left <= '0; done <= 1'b0; refused <= 1'b0;
        end else begin
            if (r_req && r_we && st == IDLE)
                case (r_addr)
                    2'd0: src <= r_wdata;
                    2'd1: dst <= r_wdata;
                    2'd2: len <= r_wdata[31:0];
                    default: if (r_wdata[0]) begin
                        at      <= src;
                        to      <= dst;
                        left    <= len;
                        refused <= !good(src) || !good(dst) || len == '0;
                        done    <= !good(src) || !good(dst) || len == '0;
                        if (good(src) && good(dst) && len != '0) st <= READ;
                    end
                endcase
            case (st)
                READ:  if (d_ack) st <= WRITE;
                WRITE: if (d_ack) begin
                    at   <= at + 64'd64;
                    to   <= to + 64'd64;
                    left <= left - 32'd64;
                    st   <= READ;
                    if (left <= 32'd64) begin
                        st   <= IDLE;
                        done <= 1'b1;
                    end
                end
                default: ;
            endcase
        end
    always_ff @(posedge clk) if (st == READ && d_ack) buf_q <= d_rline;
endmodule : pkg_dma
