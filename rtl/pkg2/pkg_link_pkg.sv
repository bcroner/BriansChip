// Messages between dies, and the address map of the two-package system.
//
// Eight dies, four per package:
//   0 BriansAGIOptimizer  1 BriansRISCV-256  2 BriansArch  3 BriansSupercompute   (package 1)
//   4 BriansOmnibus 0     5 BriansOmnibus 1  6 BWGFGPU 0   7 BWGFGPU 1            (package 2)
//
// A global address names a die and an address inside it:
//   [47] = 1, [46:44] = die, [43:0] = the die's own (local) address.
// Every die's memory is at local 0x8000_0000, so a program can use the same
// local address map on any die and add the die's window to reach another one.
//
// Each die has at most one request to other dies in flight, so no more than
// eight requests and eight answers exist in the whole system. Every receive
// queue holds eight; links therefore need no back-pressure, and requests and
// answers travel on separate networks.
package pkg_link_pkg;
    localparam int unsigned QDEPTH = 8;
    /* verilator lint_off UNUSEDPARAM */
    localparam logic [2:0] DIE_AGI = 3'd0, DIE_CPU = 3'd1, DIE_ARCH = 3'd2, DIE_SUPER = 3'd3;
    localparam logic [2:0] DIE_OMNI0 = 3'd4, DIE_OMNI1 = 3'd5, DIE_GFX0 = 3'd6, DIE_GFX1 = 3'd7;
    /* verilator lint_on UNUSEDPARAM */
    // the die of each package that holds the package-to-package link
    localparam logic [2:0] GATEWAY1 = DIE_ARCH, GATEWAY2 = DIE_OMNI0;

    typedef struct packed {
        logic        we;       // write a doubleword (else read)
        logic        line;     // read 64 bytes (else 8)
        logic [43:0] addr;     // local address in the target die
        logic [63:0] wdata;
        logic [7:0]  wmask;
        logic [2:0]  src;      // die to answer
        logic [2:0]  dst;      // always the low bits: the router looks here
    } req_t;
    typedef struct packed {
        logic [511:0] line;    // a doubleword read answers in [63:0]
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
