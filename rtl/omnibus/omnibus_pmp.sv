// Physical memory protection: 16 entries (OFF, TOR, NAPOT; lock bits) at 4 KB granularity.
//   * With whole-page granularity every access lies in one page, so a check is one lookup of a
//     page number. NA4 cannot be selected.
//   * The ranges are decoded into registers one cycle after a CSR write. The hart refetches after
//     every write, and its micro-TLBs ask again, which takes longer than that.
//   * Physical pages have PW bits (addresses end at 4 GB as built). Anything above faults before it gets here.
// With no matching entry, M mode is allowed and S and U mode are not.
module omnibus_pmp #(
    parameter int PW = 20
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        csr_we,
    input  logic [11:0] csr_addr,
    input  logic [63:0] csr_wdata,
    output logic [63:0] csr_rdata,
    output logic        csr_hit,           // csr_addr is one of ours

    input  logic [PW-1:0] i_page,            // fetch
    input  logic [1:0]  i_priv,
    output logic        i_ok,
    input  logic [PW-1:0] d_page,            // load, store
    input  logic [1:0]  d_priv,
    input  logic        d_write,
    output logic        d_ok,
    input  logic [PW-1:0] w_page,            // page-table read, always S mode
    output logic        w_ok
);
    logic [7:0]  cfg  [0:15];              // L 00 A[1:0] X W R
    logic [53:0] addr [0:15];
    logic [15:0] on;
    logic [PW:0] lo [0:15], hi [0:15];     // decoded: pages lo <= p < hi

    logic is_cfg, is_addr;
    assign is_cfg  = (csr_addr == 12'h3A0) || (csr_addr == 12'h3A2);
    assign is_addr = (csr_addr[11:4] == 8'h3B);
    assign csr_hit = is_cfg || is_addr;
    logic [53:0] sel;
    assign sel = addr[csr_addr[3:0]];
    always_comb begin
        csr_rdata = 64'd0;
        if (is_cfg) for (int k = 0; k < 8; k = k + 1) csr_rdata[k*8 +: 8] = cfg[{csr_addr[1], 3'(k)}];
        else if (is_addr) csr_rdata = cfg[csr_addr[3:0]][4] ? {10'd0, sel[53:9], 9'h1FF} : {10'd0, sel[53:10], 10'd0};
    end

    function automatic logic [PW:0] clip(input logic [44:0] p);
        clip = (p[44:PW] != '0) ? {1'b1, {PW{1'b0}}} : p[PW:0];
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            on <= 16'd0;
            for (int k = 0; k < 16; k = k + 1) begin cfg[k] <= 8'd0; addr[k] <= 54'd0; lo[k] <= '0; hi[k] <= '0; end
        end else begin
            if (csr_we && is_cfg)
                for (int k = 0; k < 8; k = k + 1)
                    if (!cfg[{csr_addr[1], 3'(k)}][7]) begin
                        cfg[{csr_addr[1], 3'(k)}] <= {csr_wdata[k*8 + 7], 2'b00, csr_wdata[k*8 + 3 +: 2], csr_wdata[k*8 + 2],
                                                      csr_wdata[k*8 + 1] && csr_wdata[k*8], csr_wdata[k*8]};           // W without R is reserved
                        if (csr_wdata[k*8 + 3 +: 2] == 2'd2) cfg[{csr_addr[1], 3'(k)}][4:3] <= cfg[{csr_addr[1], 3'(k)}][4:3];
                    end
            for (int k = 0; k < 16; k = k + 1) begin
                logic        next_locks;           // a locked TOR entry also locks the address below it
                logic [44:0] a, m;
                next_locks = (k < 15) && cfg[(k + 1) % 16][7] && (cfg[(k + 1) % 16][4:3] == 2'd1);
                if (csr_we && is_addr && csr_addr[3:0] == 4'(k) && !cfg[k][7] && !next_locks) addr[k] <= csr_wdata[53:0];
                on[k] <= (cfg[k][4:3] != 2'd0);
                a = addr[k][53:9];                 // NAPOT: bit 9 and up hold the size
                m = a ^ (a + 45'd1);
                if (cfg[k][4]) begin
                    lo[k] <= clip({1'b0, a[44:1] & ~m[44:1]});
                    hi[k] <= clip({1'b0, a[44:1] & ~m[44:1]} + {1'b0, m[44:1]} + 45'd1);
                end else begin
                    lo[k] <= (k == 0) ? '0 : clip({1'b0, addr[(k + 15) % 16][53:10]});
                    hi[k] <= clip({1'b0, addr[k][53:10]});
                end
            end
        end
    end

    // the lowest-numbered matching entry decides
    logic [15:0] im, dm, wm;
    logic [7:0]  ic, dc, wc;
    always_comb begin
        ic = 8'd0; dc = 8'd0; wc = 8'd0;
        for (int k = 15; k >= 0; k = k - 1) begin
            im[k] = on[k] && ({1'b0, i_page} >= lo[k]) && ({1'b0, i_page} < hi[k]);
            dm[k] = on[k] && ({1'b0, d_page} >= lo[k]) && ({1'b0, d_page} < hi[k]);
            wm[k] = on[k] && ({1'b0, w_page} >= lo[k]) && ({1'b0, w_page} < hi[k]);
            if (im[k]) ic = cfg[k];
            if (dm[k]) dc = cfg[k];
            if (wm[k]) wc = cfg[k];
        end
        i_ok = ic[2] || (i_priv == 2'b11 && !ic[7]);
        d_ok = (d_write ? dc[1] : dc[0]) || (d_priv == 2'b11 && !dc[7]);
        w_ok = wc[0];
    end
endmodule
