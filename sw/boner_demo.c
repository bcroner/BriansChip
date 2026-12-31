// BriansBonerCores accelerator on BriansChip (0x3000_2000): 2-SAT edge DMA,
// the four cores loaded and run from the CPU (a 3-SAT search), the HBM clause
// streamer (propagation and a contradiction), and the hardware CDCL engine
// (SAT and UNSAT cases).
#include "brv.h"
#include "boner_mmio.h"
#include "boner_test.c"

int main(void) {
    if (CSRR(mhartid) != 0) { for (;;) {} }

    *BONER_CTRL = 0x1U;
    uint32_t edges[4] = {
        boner_pack_2sat_edge(240, 1, 180, 0),
        boner_pack_2sat_edge(180, 0,   2, 1),
        boner_pack_2sat_edge(240, 1,   2, 0),
        boner_pack_2sat_edge(  3, 1,   4, 1)
    };
    boner_dma_stream_edges(edges, 4, /*dst_vreg=*/1, /*core_mask=*/0xF);
    if ((*BONER_DMA_STATUS >> 16) != 4U) fail(1);
    puts_("boner_demo: 4 2SAT edges streamed via DMA\n");

    int r = boner_run_selftest();
    if (r != 0) { puts_("boner_demo: selftest failed at step "); putu((uint64_t)(-r)); putc_('\n'); fail(10U + (uint32_t)(-r)); }
    puts_("boner_demo: 4 cores searched 4 assignments of an 8-clause 3-SAT formula\n");
    puts_("boner_demo: HBM clause stream propagated x2 -> x3 -> x4 -> !x5 and found the contradiction\n");
    puts_("boner_demo: CDCL engine SAT and UNSAT (");
    putu(*BONER_CDCL_DECISIONS); puts_(" decisions, 2 conflicts) correct\n");
    pass();
    return 0;
}
