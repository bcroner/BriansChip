// BriansChip end to end: the CPU runs GPU programs.
//
// For each job the testbench left at 0x9000_0000 (one compiled 64-bit adder
// per group), hart 0:
//   1. turns the group's clock on and takes it out of reset,
//   2. claims it for process PID through its window,
//   3. loads its configuration from HBM with a DMA channel (all jobs at once),
//   4. starts all groups, and waits for each to finish (the done interrupt
//      must be pending and MEIP visible in mip),
//   5. copies every gate result back to HBM with a DMA channel,
//   6. checks the 64 sum bits against a + b, and one result word through the
//      window against the DMA copy.
#include "brv.h"
#include "brc.h"

#define PID 7

struct job { uint64_t group, cfg, count, units, a, b, map, result; };

static void wait_dma(int c) { while (!(*DMA_CTRL(c) & 2)) {} }

int main(void) {
    if (CSRR(mhartid) != 0) for (;;) __asm__ volatile("wfi");
    volatile uint64_t* blob = (volatile uint64_t*)0x90000000UL;
    if (blob[0] != 0x42524E4348495021ULL) fail(1);
    const uint64_t jobs = blob[1];
    const struct job* J = (const struct job*)(blob + 2);
    const uint64_t info = *GPU_INFO;
    puts_("BriansChip: "); putu(info & 0xFFFF); puts_(" GPU groups of "); putu(info >> 32);
    puts_(" units, "); putu((info >> 16) & 0xFF); puts_(" DMA channels\n");

    uint64_t mask = 0;
    for (uint64_t j = 0; j < jobs; ++j) mask |= 1ULL << J[j].group;
    *GPU_CLK_EN(0) = mask;            // clocks on
    *GPU_RESET(0)  = ~mask;           // out of reset
    *GPU_PID = PID;
    for (uint64_t j = 0; j < jobs; ++j) *GWIN(J[j].group, GROUP_PIDREG) = PID;   // claim
    for (uint64_t j = 0; j < jobs; ++j) {
        if (*GWIN(J[j].group, GROUP_PIDREG) != PID) fail(2);
        *DMA_SRC(j) = J[j].cfg; *DMA_COUNT(j) = J[j].count; *DMA_GROUP(j) = J[j].group; *DMA_PID(j) = PID;
        *DMA_CTRL(j) = DMA_START_LOAD;
    }
    for (uint64_t j = 0; j < jobs; ++j) wait_dma((int)j);
    puts_("configurations loaded by DMA\n");

    // the inputs are part of the configuration, so the groups already compute
    // once while loading; wait for that, then clear its done edges
    while ((*GPU_DONE(0) & mask) != mask) {}
    *GPU_IRQ_PEND(0) = mask;
    *GPU_IRQ_EN(0)   = mask;
    *GPU_HART_IRQ    = 1;             // to hart 0 (MEIP; interrupts stay disabled in mstatus)
    const uint64_t t0 = *(volatile uint64_t*)0x0200BFF8UL;
    for (uint64_t j = 0; j < jobs; ++j) *GWIN(J[j].group, GROUP_GO) = 1;
    while ((*GPU_DONE(0) & mask) != mask || (*GPU_IRQ_PEND(0) & mask) != mask) {}
    const uint64_t t1 = *(volatile uint64_t*)0x0200BFF8UL;
    if (!(CSRR(mip) & (1u << 11))) fail(3);
    puts_("all groups done in "); putu(t1 - t0); puts_(" cycles; interrupt pending\n");
    *GPU_IRQ_PEND(0) = mask;
    if (CSRR(mip) & (1u << 11)) fail(4);

    for (uint64_t j = 0; j < jobs; ++j) {
        *DMA_RD(j) = 0x800; *DMA_RUN(j) = 8; *DMA_STRIDE(j) = 0x10000;
        *DMA_COUNT(j) = 8 * J[j].units; *DMA_GROUP(j) = J[j].group; *DMA_DST(j) = J[j].result;
        *DMA_CTRL(j) = DMA_START_BACK;
    }
    for (uint64_t j = 0; j < jobs; ++j) wait_dma((int)j);

    int bad = 0;
    for (uint64_t j = 0; j < jobs; ++j) {
        const uint32_t* map = (const uint32_t*)J[j].map;
        const uint32_t* res = (const uint32_t*)J[j].result;
        uint64_t sum = 0;
        for (int i = 0; i < 64; ++i) {
            const uint32_t u = map[i] >> 16, g = map[i] & 0xFFFF;
            sum |= (uint64_t)((res[u * 8 + g / 32] >> (g % 32)) & 1) << i;
        }
        const uint32_t u0 = map[0] >> 16, w0 = (map[0] & 0xFFFF) / 32;
        const uint32_t direct = *GWIN(J[j].group, (u0 << 16) | (0x800 + w0));
        puts_("group "); putu(J[j].group); puts_(": GPU sum ");
        puts_(sum == J[j].a + J[j].b ? "correct" : "WRONG");
        puts_(direct == res[u0 * 8 + w0] ? ", window read matches DMA\n" : ", window read DIFFERS\n");
        bad += sum != J[j].a + J[j].b || direct != res[u0 * 8 + w0];
    }
    if (bad) fail(5);
    pass();
    return 0;
}
