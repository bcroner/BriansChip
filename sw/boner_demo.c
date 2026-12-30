#include "brv.h"
#include "boner_mmio.h"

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
    if ((*BONER_DMA_STATUS >> 16) == 4) {
        puts_("boner_demo: 4 2SAT edges streamed via DMA!\n");
        pass();
    }
    fail(1);
    return 0;
}
