// BriansBonerCores accelerator: the cases boner_demo does not reach.
//   1  a second edge DMA waits for its own end; a DMA of no edges ends
//   2  a scheduler interrupt returns a core to where it was
//   3  the search engine with 40 variables and all 64 clause lines
//   4  stopping a search that would run for years, then a new solve
//   5  clause passes and searches from HBM while the other three harts and two
//      GPU DMA channels use the same HBM channel; no answer may go to the wrong requester
//   6  resetting the block during a search from HBM, then a new solve
#include "brv.h"
#include "boner_mmio.h"
#include "brc.h"

#define LINE 0x40000U                  /* the clause lines, in channel NCH-1 */
#define WORDS 2048                     /* 16 KB per hart: twice the L1D */

static volatile uint32_t stop_flag;
static volatile uint32_t rounds[NUM_HARTS], bad[NUM_HARTS];
static uint64_t area[NUM_HARTS][WORDS] __attribute__((aligned(64)));

/* harts 1-3: write and check memory that keeps missing the L1D */
static void traffic(unsigned h) {
    for (uint32_t r = 1; !stop_flag; ++r) {
        for (unsigned i = 0; i < WORDS && !stop_flag; i += 8)
            area[h][i] = ((uint64_t)r << 32) ^ (i * 0x9E3779B9UL) ^ h;
        for (unsigned i = 0; i < WORDS && !stop_flag; i += 8)
            if (area[h][i] != (((uint64_t)r << 32) ^ (i * 0x9E3779B9UL) ^ h)) bad[h] = 1;
        __asm__ volatile("fence");
        rounds[h] = r;
    }
}

static void clear_table(void) {
    *BONER_CDCL_CLAUSE_IDX = 0;
    for (unsigned i = 0; i < 1024; ++i) *BONER_CDCL_CLAUSE_DATA = 0;
}

/* x -> y */
static uint32_t E(unsigned x, int xt, unsigned y, int yt) { return boner_pack_edge12((uint16_t)x, xt, (uint16_t)y, yt); }

/* four edges that no values of a and b satisfy */
static void unsat_core(uint32_t* e, unsigned a, unsigned b) {
    e[0] = E(a, 1, b, 1); e[1] = E(a, 1, b, 0); e[2] = E(a, 0, b, 1); e[3] = E(a, 0, b, 0);
}

static void put_line(uint32_t line, const uint32_t* e, unsigned n) {
    volatile uint32_t* p = boner_hbm_line(line);
    for (unsigned i = 0; i < 16; ++i) p[i] = i < n ? e[i] : 0U;
    for (unsigned i = 0; i < 16; ++i) if (p[i] != (i < n ? e[i] : 0U)) fail(20);   /* also waits for the posted stores */
}

int main(void) {
    const unsigned h = (unsigned)CSRR(mhartid);
    if (h != 0) { traffic(h); for (;;) {} }
    uint32_t e[8], st;
    *BONER_CTRL = 0; *BONER_CTRL = 1;

    /* 1. DMA */
    uint32_t many[64];
    for (unsigned i = 0; i < 64; ++i) many[i] = i;
    boner_dma_stream_edges(many, 2, 1, 0x1);
    boner_dma_stream_edges(many, 64, 1, 0x1);
    if ((*BONER_DMA_STATUS >> 16) != 64U) fail(1);
    boner_dma_stream_edges(many, 0, 1, 0x1);
    if ((*BONER_DMA_STATUS >> 16) != 0U) fail(1);
    puts_("boner_stress: DMA back to back and empty\n");

    /* 2. interrupt: the core loops until its handler (0x3C0) sets x12 */
    const uint32_t loop[4] = { 0x00060063U /* beq x12, x0, . */, boner_addi(10, 0, 77), BONER_ECALL, BONER_ECALL };
    const uint32_t hand[2] = { boner_addi(12, 0, 1), 0x30200073U /* mret */ };
    boner_core_load(2, 0, loop, 4);
    *BONER_MEM_ADDR = 240U | (2U << 12);
    for (unsigned i = 0; i < 2; ++i) *BONER_MEM_DATA = hand[i];
    *BONER_RUN = 0x4U;
    *BONER_CTRL = 1U | (0x4U << 8);
    for (unsigned t = 0; !((*BONER_RUN >> 6) & 1U); ++t) if (t > 1000) fail(2);
    if (*BONER_CORE_R10(2) != 77U) fail(2);
    *BONER_CTRL = 1U; *BONER_RUN = 0;
    puts_("boner_stress: core interrupt and return\n");

    /* 3. x2 .. x41, one edge per line in lines 24-63: x2 -> !x3 -> x4 -> !x5 ...
     *    satisfiable, and only after 20 conflicts (the engine tries true first) */
    clear_table();
    for (unsigned v = 2; v < 41; ++v) {
        e[0] = E(v, 1, v + 1, 0);
        boner_cdcl_upload_edges((uint16_t)((22 + v) * 16), e, 1);
    }
    e[0] = E(41, 1, 2, 0);
    boner_cdcl_upload_edges(63 * 16, e, 1);
    st = boner_cdcl_solve(41, 64, 0);
    if ((st & 0xFU) != BONER_CDCL_STAT_SAT || *BONER_CDCL_CONFLICTS != 20U || *BONER_CDCL_DECISIONS != 60U) fail(3);
    boner_cdcl_stop();
    puts_("boner_stress: 40 variables, 64 clause lines: SAT\n");

    /* 4. the last two variables conflict: 2^38 branches before UNSAT */
    clear_table();
    unsat_core(e, 40, 41);
    boner_cdcl_upload_edges(0, e, 4);
    *BONER_CDCL_BASE_ADDR = 0; *BONER_CDCL_CFG = 41U | (1U << 16); *BONER_CDCL_CTRL = 1U;
    while (*BONER_CDCL_CONFLICTS < 50U) {}
    if ((*BONER_CDCL_STATUS & 0xFU) != BONER_CDCL_STAT_BUSY) fail(4);
    *BONER_CDCL_CTRL = 0;
    for (unsigned t = 0; *BONER_CDCL_STATUS & BONER_CDCL_STAT_BUSY; ++t) if (t > 1000) fail(4);
    unsat_core(e, 2, 3);
    boner_cdcl_upload_edges(0, e, 4);
    st = boner_cdcl_solve(3, 1, 0);
    if ((st & 0xFU) != BONER_CDCL_STAT_UNSAT || *BONER_CDCL_CONFLICTS != 2U) fail(4);
    boner_cdcl_stop();
    st = boner_cdcl_solve(9, 0, 0);                          /* no clauses at all */
    if ((st & 0xFU) != BONER_CDCL_STAT_SAT) fail(4);
    boner_cdcl_stop();
    puts_("boner_stress: search stopped, next solve UNSAT\n");

    /* 5. from HBM, 80 lines (more than the table): x2 -> x3 -> ... -> x82 */
    for (unsigned v = 2; v < 82; ++v) { e[0] = E(v, 1, v + 1, 1); put_line(LINE + v - 2, e, 1); }
    unsat_core(e, 2, 3);
    put_line(LINE + 100, e, 4);
    const uint32_t r0 = rounds[1] + rounds[2] + rounds[3];
    /* two GPU DMA channels read 800 KB each, four lines in flight, into a group
     * whose clock is off: reads in flight on the channel whenever a pass starts */
    for (int c = 0; c < 2; ++c) {
        *DMA_SRC(c) = 0x90000000UL; *DMA_COUNT(c) = 100000; *DMA_GROUP(c) = (uint64_t)c; *DMA_PID(c) = 1;
        *DMA_CTRL(c) = DMA_START_LOAD;
    }
    for (unsigned k = 0; k < 40; ++k) {
        *BONER_HBM_ASSIGN = 1U << 31;
        *BONER_HBM_ASSIGN = 2U | (1U << 16);
        *BONER_HBM_ADDR = LINE; *BONER_HBM_BEATS = 80U; *BONER_HBM_CTRL = 1U;
        /* the engine reads the same channel at the same time */
        st = boner_cdcl_solve(3, 1, BONER_CDCL_FROM_HBM | (LINE + 100));
        if ((st & 0xFU) != BONER_CDCL_STAT_UNSAT || *BONER_CDCL_CONFLICTS != 2U) fail(5);
        boner_cdcl_stop();
        while (!(*BONER_HBM_STATUS & 2U)) {}
        if (*BONER_HBM_STATUS != ((80U << 16) | 2U)) fail(6);
        *BONER_HBM_PROBE = 82U;
        if ((*BONER_HBM_PROBE & 3U) != 1U) fail(6);
    }
    st = boner_cdcl_solve(82, 80, BONER_CDCL_FROM_HBM | LINE);
    if ((st & 0xFU) != BONER_CDCL_STAT_SAT || *BONER_CDCL_DECISIONS != 81U) fail(5);
    boner_cdcl_stop();
    *BONER_HBM_BEATS = 0; *BONER_HBM_CTRL = 1U;              /* an empty pass ends */
    for (unsigned t = 0; !(*BONER_HBM_STATUS & 2U); ++t) if (t > 1000) fail(6);
    puts_("boner_stress: streamer and engine from HBM, with traffic from 3 harts and 2 DMA channels\n");

    /* 6. reset with reads in flight */
    for (unsigned k = 0; k < 20; ++k) {
        *BONER_CDCL_BASE_ADDR = BONER_CDCL_FROM_HBM | LINE;
        *BONER_CDCL_CFG = 82U | (80U << 16);
        *BONER_CDCL_CTRL = 1U;
        for (unsigned d = 0; d < k; ++d) (void)*BONER_CDCL_STATUS;
        *BONER_CDCL_CTRL = 0; *BONER_CTRL = 0; *BONER_CTRL = 1;
        st = boner_cdcl_solve(3, 1, BONER_CDCL_FROM_HBM | (LINE + 100));
        if ((st & 0xFU) != BONER_CDCL_STAT_UNSAT || *BONER_CDCL_CONFLICTS != 2U) fail(7);
        boner_cdcl_stop();
    }
    for (int c = 0; c < 2; ++c)
        for (unsigned t = 0; !(*DMA_CTRL(c) & 2); ++t) if (t > 100000) fail(10);      /* a lost answer hangs a lane */
    const uint32_t r1 = rounds[1] + rounds[2] + rounds[3];
    stop_flag = 1;
    if (r1 == r0) fail(8);
    if (bad[1] | bad[2] | bad[3]) fail(9);
    puts_("boner_stress: reset during a search; all memory traffic intact\n");
    pass();
    return 0;
}
