// Micro-TLB: remembers the final physical page, all checks passed, for the last few pages used.
// A hit is one comparison, so the common case is fast. A miss takes the long road one registered
// step at a time: Sv39, then the page watch, then physical memory protection.
//   * Entries are tagged with the privilege state they were checked under, and hold read and
//     write permission separately; a hit can therefore never fault.
//   * Only RAM is remembered. An I/O page is good for the one access that asked (`io`).
//   * Everything is dropped when translation, protection or the page watch is reprogrammed.
// Physical pages have PW bits. RAM is RAM_PAGES pages from 2 GB up; below it is I/O, and with LINKS
// so is an address with bit 47 alone set above that: another die (bcroner/BriansChip, docs/PACKAGE2.md).
module omnibus_utlb #(
    parameter int N = 4,                    // entries, a power of two
    parameter int PW = 20,
    parameter logic [51:0] RAM_PAGES = 52'h8_0000,
    parameter bit LINKS = 1'b0
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clear,              // reprogrammed: forget every entry
    input  logic        kill,               // the access is finished or gone

    input  logic        need,
    input  logic [51:0] page,
    input  logic [4:0]  mode,
    input  logic        write,
    input  logic        ram_only,           // an I/O page is an access fault
    input  logic        misaligned,         // and so is this one on an I/O page
    output logic        hit,
    output logic        io,
    output logic [PW-1:0] pa_page,

    output logic        fault,              // held until kill
    output logic [1:0]  kind,               // 0 page fault, 1 access fault, 2 watched page, 3 misaligned
    output logic [PW-1:0] fault_page,         // after Sv39, before the page watch

    // the long road
    output logic        x_req,
    output logic [51:0] x_page,
    output logic        x_write,
    input  logic        x_ok,
    input  logic        x_fault,
    input  logic        x_access,
    input  logic [51:0] x_pa_page,
    output logic [51:0] w_page,
    input  logic        w_hit,
    input  logic        w_trap,
    input  logic [51:0] w_pa_page,
    output logic [PW-1:0] p_page,
    input  logic        p_ok
);
    localparam int L = $clog2(N);
    logic [N-1:0] v, r, w;
    logic [51:0]  tag  [0:N-1];
    logic [4:0]   tmod [0:N-1];
    logic [PW-1:0] pg  [0:N-1];
    logic [N-1:0] same;
    logic [L-1:0] next;
    logic         io_v;
    logic [PW-1:0] io_pg;

    always_comb begin
        hit = io_v; pa_page = io_v ? io_pg : '0;
        for (int k = 0; k < N; k = k + 1) begin
            same[k] = v[k] && (tag[k] == page) && (tmod[k] == mode);
            if (same[k] && (write ? w[k] : r[k])) begin hit = 1'b1; pa_page = pa_page | pg[k]; end      // at most one matches
        end
    end
    assign io = io_v;

    typedef enum logic [1:0] { S_IDLE, S_XLATE, S_WATCH, S_PROTECT } state_t;
    state_t      st;
    logic [51:0] q;
    logic [4:0]  qmode;
    logic        qram, qmis;
    assign x_req  = (st == S_XLATE);
    assign w_page = q;
    assign p_page = q[PW-1:0];
    logic q_ram, q_io;
    assign q_ram = (q >= 52'h8_0000) && (q < 52'h8_0000 + RAM_PAGES);
    assign q_io  = (q < 52'h8_0000) || (LINKS && q[51:35] == 17'd1);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v <= '0; r <= '0; w <= '0; next <= '0; io_v <= 1'b0; io_pg <= '0; fault <= 1'b0; kind <= 2'd0; fault_page <= '0;
            st <= S_IDLE; q <= 52'd0; qmode <= 5'd0; x_page <= 52'd0; x_write <= 1'b0; qram <= 1'b0; qmis <= 1'b0;
            for (int k = 0; k < N; k = k + 1) begin tag[k] <= 52'd0; tmod[k] <= 5'd0; pg[k] <= '0; end
        end else begin
            case (st)
                S_IDLE: if (need && !hit && !fault) begin
                    st <= S_XLATE; x_page <= page; x_write <= write; qmode <= mode; qram <= ram_only; qmis <= misaligned;
                end
                S_XLATE: begin
                    q <= x_pa_page;
                    if (x_fault)   begin st <= S_IDLE; fault <= 1'b1; kind <= {1'b0, x_access}; end
                    else if (x_ok) st <= S_WATCH;
                end
                S_WATCH: begin
                    fault_page <= q[PW-1:0];
                    if (w_trap) begin st <= S_IDLE; fault <= 1'b1; kind <= 2'd2; end
                    else begin st <= S_PROTECT; if (w_hit) q <= w_pa_page; end
                end
                default: begin
                    st <= S_IDLE;
                    if ((!q_ram && !q_io) || !p_ok || (!q_ram && qram)) begin fault <= 1'b1; kind <= 2'd1; end
                    else if (!q_ram && qmis) begin fault <= 1'b1; kind <= 2'd3; end
                    else if (!q_ram) begin io_v <= 1'b1; io_pg <= q[PW-1:0]; end
                    else begin
                        logic         old;
                        logic [L-1:0] s;
                        old = 1'b0; s = next;
                        for (int k = 0; k < N; k = k + 1) if (v[k] && tag[k] == x_page && tmod[k] == qmode) begin old = 1'b1; s = L'(k); end
                        if (!old) next <= next + L'(1);
                        v[s] <= 1'b1; tag[s] <= x_page; tmod[s] <= qmode; pg[s] <= q[PW-1:0];
                        r[s] <= !x_write || (old && r[s]);
                        w[s] <= x_write || (old && w[s]);
                    end
                end
            endcase
            if (kill) begin st <= S_IDLE; fault <= 1'b0; io_v <= 1'b0; end
            if (clear) begin st <= S_IDLE; v <= '0; end
        end
    end
endmodule
