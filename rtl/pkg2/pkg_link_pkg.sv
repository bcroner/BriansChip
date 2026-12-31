// Messages between the two packages, and between the dies of package 2.
//
// Eight dies, four per package:
//   0 BriansRISCV-256     1 BriansAGIOptimizer  2 BriansSupercompute  3 BriansArch   (package 1)
//   4 BriansOmnibus 0     5 BriansOmnibus 1     6 BWGFGPU 0           7 BWGFGPU 1    (package 2)
//
// A global address names a die and something in it:
//   [47] = 1    [46:44] die    [43:42] space    [41:0] address
//   space 0  memory and whatever else the die has on its own address map
//   space 1  package 1 dies: accelerator registers. BriansOmnibus, from its own
//            cores only: this die's copy engine (pkg_dma.sv)
//   space 2  package 1 dies: doorbell; the value lands in the mailbox that has the die's own number
//
// Each die of package 2 has at most one request to other dies open, and
// package 1 has one in all, so no more than eight requests and eight answers
// exist. Every receive queue holds eight; links therefore need no
// back-pressure. Requests and answers travel on separate networks.
//
// This file and pkg_fifo.sv are the same in bcroner/BriansChip (rtl/pkg2) and
// bcroner/BriansBonerCores (rtl/pkg).
package pkg_link_pkg;
    localparam int unsigned QDEPTH = 8;
    /* verilator lint_off UNUSEDPARAM */
    localparam logic [2:0] DIE_CPU = 3'd0, DIE_AGI = 3'd1, DIE_SC = 3'd2, DIE_ARCH = 3'd3;
    localparam logic [2:0] DIE_OMNI0 = 3'd4, DIE_OMNI1 = 3'd5, DIE_GFX0 = 3'd6, DIE_GFX1 = 3'd7;
    localparam logic [1:0] SPACE_MEM = 2'd0, SPACE_REG = 2'd1, SPACE_BELL = 2'd2;
    // the die of each package that holds the package-to-package link
    localparam logic [2:0] GATEWAY1 = DIE_CPU, GATEWAY2 = DIE_OMNI0;
    /* verilator lint_on UNUSEDPARAM */

    typedef struct packed {
        logic         we;
        logic         line;     // 64 bytes; else 8, in wdata[63:0] under wmask[7:0]
        logic [43:0]  addr;     // space and address
        logic [511:0] wdata;
        logic [63:0]  wmask;
        logic [2:0]   src;      // die to answer
        logic [2:0]   dst;      // always the low bits: the router looks here
    } req_t;
    typedef struct packed {
        logic [511:0] line;     // an 8-byte read answers in [63:0]; a write answers too
        logic [2:0]   dst;
    } rsp_t;
    localparam int unsigned REQ_W = $bits(req_t);
    localparam int unsigned RSP_W = $bits(rsp_t);

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic is_global(input logic [63:0] a);
        return a[63:47] == 17'd1;
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */
endpackage : pkg_link_pkg
