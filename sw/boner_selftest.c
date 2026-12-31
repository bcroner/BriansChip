#include "brv.h"
#include "boner_mmio.h"

int main(void) {
    if (CSRR(mhartid) != 0) { for (;;) {} }

    /* 1. Reset and enable BriansBonerCores cluster */
    *BONER_CTRL = 0x0U;
    *BONER_CTRL = 0x1U;
    if ((*BONER_CTRL & 0x1U) == 0U) {
        fail(1);
    }

    /* 2. 256-Var 2-SAT DMA engine check */
    uint32_t dma_edges[4] = {
        boner_pack_2sat_edge(240, 1, 180, 0),
        boner_pack_2sat_edge(180, 0,   2, 1),
        boner_pack_2sat_edge(240, 1,   2, 0),
        boner_pack_2sat_edge(  3, 1,   4, 1)
    };
    boner_dma_stream_edges(dma_edges, 4, /*dst_vreg=*/1, /*core_mask=*/0xF);
    if ((*BONER_DMA_STATUS >> 16) != 4U) {
        fail(2);
    }

    /* 3. Hardware CDCL Engine (0x80..0x9C): SAT after backjump */
    uint32_t cdcl_sat[2] = {
        boner_pack_edge12(2, 1, 3, 1),
        boner_pack_edge12(2, 1, 3, 0)
    };
    boner_cdcl_upload_edges(0, cdcl_sat, 2);
    uint32_t st = boner_cdcl_solve(3, 1, 0);
    uint32_t sat_conflicts = *BONER_CDCL_CONFLICTS;
    uint32_t sat_decisions = *BONER_CDCL_DECISIONS;
    if ((st & BONER_CDCL_STAT_SAT) == 0U || sat_conflicts == 0U) {
        fail(3);
    }
    boner_cdcl_stop();

    /* 4. Hardware CDCL Engine (0x80..0x9C): UNSAT exhaustion */
    uint32_t cdcl_unsat[4] = {
        boner_pack_edge12(2, 1, 3, 1),
        boner_pack_edge12(2, 1, 3, 0),
        boner_pack_edge12(2, 0, 3, 1),
        boner_pack_edge12(2, 0, 3, 0)
    };
    boner_cdcl_upload_edges(0, cdcl_unsat, 4);
    st = boner_cdcl_solve(3, 1, 0);
    uint32_t unsat_conflicts = *BONER_CDCL_CONFLICTS;
    if ((st & BONER_CDCL_STAT_UNSAT) == 0U || unsat_conflicts != 2U) {
        fail(4);
    }
    boner_cdcl_stop();

    puts_("boner_selftest: DMA=4 SAT(conflicts=");
    putu(sat_conflicts);
    puts_(", decisions=");
    putu(sat_decisions);
    puts_(") UNSAT(conflicts=");
    putu(unsat_conflicts);
    puts_(") PASS!\n");
    pass();
    return 0;
}
