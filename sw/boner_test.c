#include "boner_mmio.h"

int boner_run_selftest(void) {
    /* 1. Reset and enable Core 0 */
    *BONER_CTRL = 0x0U;
    *BONER_CTRL = 0x1U;

    if ((*BONER_CTRL & 0x1U) == 0U) {
        return -1;
    }

    /* 2-3. Stream a 2-SAT implication chain (x2 -> x3), (x3 -> x4) into v1 of core 0 */
    uint32_t edges[2];
    edges[0] = boner_pack_2sat_edge(2, 1, 3, 1);
    edges[1] = boner_pack_2sat_edge(3, 1, 4, 1);
    boner_dma_stream_edges(edges, 2, 1, 0x1);
    if ((*BONER_DMA_STATUS >> 16) != 2U) {
        return -5;
    }

    /* 4. The accelerator cores' instruction memories are not reachable from
     *    the bus yet (only from the simulator), so core execution is not
     *    tested here. */

    /* 5. A 4-beat 4,096-var HBM3 clause stream from channel line 0: wait for
     *    done (bit 1); busy can be over before the first poll. */
    *BONER_HBM_ADDR  = 0x0U;
    *BONER_HBM_BEATS = 0x4U;
    *BONER_HBM_CTRL  = 0x1U;
    while ((*BONER_HBM_STATUS & 0x2U) == 0U) {}
    if ((*BONER_HBM_STATUS >> 16) != 4U) {
        return -2;
    }

    /* 6. Test Hardware CDCL Engine (0x80..0x9C): SAT with backjump */
    uint32_t cdcl_sat[2];
    cdcl_sat[0] = boner_pack_edge12(2, 1, 3, 1);
    cdcl_sat[1] = boner_pack_edge12(2, 1, 3, 0);
    boner_cdcl_upload_edges(0, cdcl_sat, 2);

    uint32_t st = boner_cdcl_solve(3, 1, 0);
    if ((st & BONER_CDCL_STAT_SAT) == 0U || *BONER_CDCL_CONFLICTS == 0U) {
        return -3;
    }
    boner_cdcl_stop();

    /* 7. Test Hardware CDCL Engine (0x80..0x9C): UNSAT exhaustion */
    uint32_t cdcl_unsat[4];
    cdcl_unsat[0] = boner_pack_edge12(2, 1, 3, 1);
    cdcl_unsat[1] = boner_pack_edge12(2, 1, 3, 0);
    cdcl_unsat[2] = boner_pack_edge12(2, 0, 3, 1);
    cdcl_unsat[3] = boner_pack_edge12(2, 0, 3, 0);
    boner_cdcl_upload_edges(0, cdcl_unsat, 4);

    st = boner_cdcl_solve(3, 1, 0);
    if ((st & BONER_CDCL_STAT_UNSAT) == 0U || *BONER_CDCL_CONFLICTS != 2U) {
        return -4;
    }
    boner_cdcl_stop();

    return 0;
}
