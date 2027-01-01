// Sv39 address translation: an 8-entry instruction TLB, a 16-entry data TLB and one page-table
// walker that they share. Both TLBs are fully associative and hold 4 KB, 2 MB and 1 GB pages.
//   * Accessed and dirty bits are software's job (Svade): a leaf with A = 0, or D = 0 on a store,
//     raises a page fault. Such leaves are never cached, so a fixed page works at once.
//   * ASIDs are not implemented (satp.ASID reads 0): SFENCE.VMA and satp writes empty both TLBs.
//   * The walker reads page tables over the bus once the hart's own stores have drained.
module omnibus_sv39 #(
    parameter logic [63:0] RAM_BYTES = 64'h0000_0000_8000_0000
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush,            // SFENCE.VMA or a satp write
    input  logic [43:0] root_ppn,

    // instruction side
    input  logic        i_en,             // translation applies to this fetch
    input  logic [63:0] i_va,
    input  logic        i_user,
    input  logic        i_clear,          // the fetch path changed: forget a recorded fault
    output logic        i_ok,
    output logic        i_fault,
    output logic        i_access,         // the fault is an access fault, not a page fault
    output logic [63:0] i_pa,

    // data side
    input  logic        d_en,
    input  logic [63:0] d_va,
    input  logic        d_write,
    input  logic        d_user,
    input  logic        d_sum,
    input  logic        d_mxr,
    input  logic        d_clear,          // the access is finished or gone
    output logic        d_ok,
    output logic        d_fault,
    output logic        d_access,
    output logic [63:0] d_pa,

    // walker's bus port: one doubleword read, held until ack
    output logic        w_req,
    output logic [63:0] w_addr,
    input  logic        w_allow,          // physical memory protection permits w_addr
    input  logic        w_ack,
    input  logic [63:0] w_pte
);
    // leaf permission bits as in the PTE: [0] V [1] R [2] W [3] X [4] U [5] G [6] A [7] D
    logic [7:0]  iv;
    logic [15:0] dv;
    logic [26:0] ivpn [0:7],  dvpn [0:15];
    logic [1:0]  ilvl [0:7],  dlvl [0:15];
    logic [43:0] ippn [0:7],  dppn [0:15];
    logic [7:0]  iprm [0:7],  dprm [0:15];

    function automatic logic match(input logic [26:0] a, input logic [26:0] b, input logic [1:0] lvl);
        match = (a[26:18] == b[26:18]) && (lvl == 2'd2 || a[17:9] == b[17:9]) && (lvl != 2'd0 || a[8:0] == b[8:0]);
    endfunction
    function automatic logic [43:0] page(input logic [43:0] ppn, input logic [26:0] vpn, input logic [1:0] lvl);
        page = {ppn[43:18], (lvl == 2'd2) ? vpn[17:9] : ppn[17:9], (lvl != 2'd0) ? vpn[8:0] : ppn[8:0]};
    endfunction

    // ---- lookups
    logic        ih, dh, i_canon, d_canon, i_perm, d_perm, d_stale;
    logic [2:0]  is;
    logic [3:0]  ds;
    logic [7:0]  ip, dp;
    always_comb begin
        ih = 1'b0; is = 3'd0;
        for (int k = 0; k < 8; k = k + 1) if (iv[k] && match(ivpn[k], i_va[38:12], ilvl[k])) begin ih = 1'b1; is = 3'(k); end
        dh = 1'b0; ds = 4'd0;
        for (int k = 0; k < 16; k = k + 1) if (dv[k] && match(dvpn[k], d_va[38:12], dlvl[k])) begin dh = 1'b1; ds = 4'(k); end
    end
    assign ip      = iprm[is];
    assign dp      = dprm[ds];
    assign i_canon = (i_va[63:39] == {25{i_va[38]}});
    assign d_canon = (d_va[63:39] == {25{d_va[38]}});
    assign i_perm  = ip[3] && (ip[4] == i_user);
    assign d_perm  = (d_write ? dp[2] : (dp[1] || (d_mxr && dp[3]))) && (d_user ? dp[4] : (!dp[4] || d_sum));
    assign d_stale = d_write && !dp[7];                  // cached by a load; look again before faulting

    logic        if_v, if_af, df_v, df_af;                // a walk ended in a fault
    logic [26:0] if_vpn;
    assign i_ok     = !i_en || (i_canon && ih && i_perm);
    assign i_fault  = i_en && (!i_canon || (ih && !i_perm) || (if_v && if_vpn == i_va[38:12]));
    assign i_access = i_canon && !ih && if_af;
    assign i_pa     = i_en ? {8'd0, page(ippn[is], i_va[38:12], ilvl[is]), i_va[11:0]} : i_va;
    assign d_ok     = !d_en || (d_canon && dh && d_perm && !d_stale);
    assign d_fault  = d_en && (!d_canon || (dh && !d_perm) || df_v);
    assign d_access = d_canon && !(dh && !d_perm) && df_af;
    assign d_pa     = d_en ? {8'd0, page(dppn[ds], d_va[38:12], dlvl[ds]), d_va[11:0]} : d_va;

    // ---- walker
    logic        busy, side, wr, stale, gone;             // side: 1 = data; stale: flushed under way; gone: requester left
    logic [1:0]  lvl;
    logic [26:0] vpn;
    logic [43:0] base;
    logic [8:0]  idx;
    assign idx    = (lvl == 2'd2) ? vpn[26:18] : (lvl == 2'd1) ? vpn[17:9] : vpn[8:0];
    assign w_req  = busy;
    assign w_addr = {8'd0, base, idx, 3'd0};

    logic        bad, leaf, bad_leaf, in_ram;
    assign in_ram   = (w_addr >= 64'h8000_0000) && (w_addr < 64'h8000_0000 + RAM_BYTES) && w_allow;
    assign leaf     = w_pte[1] || w_pte[3];
    assign bad      = !w_pte[0] || (!w_pte[1] && w_pte[2]) || (w_pte[63:54] != 10'd0) ||
                      (!leaf && (lvl == 2'd0 || w_pte[4] || w_pte[6] || w_pte[7]));
    assign bad_leaf = !w_pte[6] || (wr && !w_pte[7] && w_pte[2]) ||
                      (lvl == 2'd2 && w_pte[27:10] != 18'd0) || (lvl == 2'd1 && w_pte[18:10] != 9'd0);

    logic [2:0]  inext;
    logic [3:0]  dnext;
    logic        done;
    assign done = busy && (w_ack || !in_ram);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            iv <= 8'd0; dv <= 16'd0; busy <= 1'b0; side <= 1'b0; wr <= 1'b0; stale <= 1'b0; gone <= 1'b0; lvl <= 2'd0;
            vpn <= 27'd0; base <= 44'd0; inext <= 3'd0; dnext <= 4'd0;
            if_v <= 1'b0; if_af <= 1'b0; if_vpn <= 27'd0; df_v <= 1'b0; df_af <= 1'b0;
        end else begin
            if (!busy) begin
                stale <= 1'b0; gone <= 1'b0; lvl <= 2'd2; base <= root_ppn;
                if (!flush) begin
                    if (d_en && !d_ok && !d_fault && !d_clear) begin
                        busy <= 1'b1; side <= 1'b1; vpn <= d_va[38:12]; wr <= d_write;
                    end else if (i_en && !i_ok && !i_fault && !i_clear) begin
                        busy <= 1'b1; side <= 1'b0; vpn <= i_va[38:12]; wr <= 1'b0;
                    end
                end
            end else begin
                if (flush) stale <= 1'b1;
                if (side ? d_clear : i_clear) gone <= 1'b1;
                if (done) begin
                    if (!in_ram || bad || (leaf && bad_leaf)) begin
                        busy <= 1'b0;
                        if (!stale && !flush && !gone) begin
                            if (side) begin df_v <= 1'b1; df_af <= !in_ram; end
                            else begin if_v <= 1'b1; if_af <= !in_ram; if_vpn <= vpn; end
                        end
                    end else if (!leaf) begin
                        base <= w_pte[53:10]; lvl <= lvl - 2'd1;
                    end else begin
                        busy <= 1'b0;
                        if (!stale && !flush) begin
                            if (side) begin
                                // replace the entry that sent us here, if there is one
                                logic       old;
                                logic [3:0] s;
                                old = 1'b0; s = dnext;
                                for (int k = 0; k < 16; k = k + 1) if (dv[k] && match(dvpn[k], vpn, dlvl[k])) begin old = 1'b1; s = 4'(k); end
                                if (!old) dnext <= dnext + 4'd1;
                                dv[s] <= 1'b1; dvpn[s] <= vpn; dlvl[s] <= lvl; dppn[s] <= w_pte[53:10]; dprm[s] <= w_pte[7:0];
                            end else begin
                                inext <= inext + 3'd1;
                                iv[inext] <= 1'b1; ivpn[inext] <= vpn; ilvl[inext] <= lvl; ippn[inext] <= w_pte[53:10]; iprm[inext] <= w_pte[7:0];
                            end
                        end
                    end
                end
            end
            if (i_clear) if_v <= 1'b0;
            if (d_clear) df_v <= 1'b0;
            if (flush) begin iv <= 8'd0; dv <= 16'd0; if_v <= 1'b0; df_v <= 1'b0; end
        end
    end
endmodule
