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

    /* 4. The four cores search four assignments of one 8-clause 3-SAT formula
     *    over x0..x4. Cores 0-2 take the clauses from v1 (2-SAT edge DMA, which
     *    moves any 32-bit words into a vector register); core 3 loads them from
     *    its own data memory with VLOAD. Each core puts the mask of satisfied
     *    clauses in x10 and halts. */
    {
        uint32_t cl[8];
        cl[0] = boner_pack_clause3(0, 0, 1, 0, 2, 0);
        cl[1] = boner_pack_clause3(0, 1, 1, 0, 3, 0);
        cl[2] = boner_pack_clause3(1, 1, 2, 0, 4, 1);
        cl[3] = boner_pack_clause3(2, 1, 3, 1, 4, 0);
        cl[4] = boner_pack_clause3(0, 0, 3, 1, 4, 1);
        cl[5] = boner_pack_clause3(1, 0, 2, 1, 3, 0);
        cl[6] = boner_pack_clause3(0, 1, 2, 0, 4, 0);
        cl[7] = boner_pack_clause3(1, 1, 3, 0, 4, 0);
        const int assign[4] = { 0x00, 0x1F, 0x0B, 0x16 };
        boner_dma_stream_edges(cl, 8, 1, 0x7);
        for (unsigned c = 0; c < 4; ++c) {
            uint32_t prog[4];
            unsigned n = 0;
            prog[n++] = boner_addi(11, 0, assign[c]);
            if (c == 3) {
                boner_core_load(3, 1, cl, 8);
                prog[n++] = boner_vload(2, 0, 0);
                prog[n++] = boner_sat3_v8(10, 2, 11);
            } else {
                prog[n++] = boner_sat3_v8(10, 1, 11);
            }
            prog[n++] = BONER_ECALL;
            boner_core_load(c, 0, prog, n);
        }
        *BONER_RUN = 0xFU;
        while (((*BONER_RUN >> 4) & 0xFU) != 0xFU) {}
        for (unsigned c = 0; c < 4; ++c) {
            uint32_t want = 0;
            for (unsigned k = 0; k < 8; ++k) want |= (uint32_t)boner_eval_clause3(cl[k], (uint64_t)assign[c]) << k;
            if (*BONER_CORE_R10(c) != want || *BONER_CORE_R10_HI(c) != 0U) return -6;
        }
        if (*BONER_CORE_R10(0) == 0xFFU || *BONER_CORE_R10(1) != 0xFFU) return -6;   /* all false fails, all true satisfies */
        *BONER_RUN = 0x0U;                             /* back to pc 0, out of halt */
        if (((*BONER_RUN >> 4) & 0xFU) != 0U) return -6;
    }

    /* 5. HBM clause streamer (it reads HBM channel NCH-1 directly): x2 = true,
     *    then 4 beats x2 -> x3, x3 -> x4, x4 -> !x5, x9 -> x10. One pass
     *    propagates the chain (one edge per beat here) and leaves x10 alone.
     *    A second pass with x5 = true as well ends in a contradiction. */
    {
        const uint64_t nch = *BONER_HBM_NCH;
        const uint64_t cline = 0x40000;                  /* line 0x40000 of channel NCH-1 */
        volatile uint32_t* beat = (volatile uint32_t*)(0x80000000UL + ((cline * nch + nch - 1U) << 6));
        const uint32_t chain[4] = {
            boner_pack_edge12(2, 1, 3, 1), boner_pack_edge12(3, 1, 4, 1),
            boner_pack_edge12(4, 1, 5, 0), boner_pack_edge12(9, 1, 10, 1)
        };
        for (unsigned b = 0; b < 4; ++b) {
            volatile uint32_t* w = beat + b * nch * 16U;   /* the channel's next line */
            for (unsigned l = 0; l < 16; ++l) w[l] = l == 0 ? chain[b] : 0U;
        }
        /* read every line back: the stores are posted, and the streamer must not
         * take the channel while they are still queued */
        uint32_t chk = 0;
        for (unsigned b = 0; b < 4; ++b) chk ^= beat[b * nch * 16U];
        if (chk != (chain[0] ^ chain[1] ^ chain[2] ^ chain[3])) return -2;

        for (int pass = 0; pass < 2; ++pass) {
            *BONER_HBM_ASSIGN = 1U << 31;
            *BONER_HBM_ASSIGN = 2U | (1U << 16);
            if (pass) *BONER_HBM_ASSIGN = 5U | (1U << 16);
            *BONER_HBM_ADDR  = (uint32_t)cline;
            *BONER_HBM_BEATS = 4U;
            *BONER_HBM_CTRL  = 1U;
            while ((*BONER_HBM_STATUS & 0x2U) == 0U) {}
            uint32_t st = *BONER_HBM_STATUS;
            if ((st >> 16) != 4U) return -2;
            if (pass == 0) {
                if (st & 0x4U) return -7;
                const uint32_t want[11] = { 0, 0, 1, 1, 1, 2, 0, 0, 0, 0, 0 };
                for (unsigned v = 2; v <= 10; ++v) {
                    *BONER_HBM_PROBE = v;
                    if ((*BONER_HBM_PROBE & 3U) != want[v]) return -7;
                }
            } else if ((st & 0x4U) == 0U) {
                return -7;
            }
        }
        *BONER_HBM_ASSIGN = 1U << 31;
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
