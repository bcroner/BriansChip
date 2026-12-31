// BriansRISCV-256 die, in the eight-die test. Runs package 1's own test
// (BriansBonerCores sw/pkg_test.c) while package 2 uses the same dies and
// links, and reaches into package 2 itself: registers, messages and blocks.
#define main pkg_test_main
#include "pkg_test.c"
#undef main
#include "eight.h"

#define PAGE       (*PEER(DIE_CPU, 0x07000000))
#define FAR(a)     ({ PAGE = (a) & ~0x7FFFFFFull; __asm__ volatile("fence"); PEER(DIE_CPU, 0x08000000 + ((a) & 0x7FFFFFFull)); })

static uint32_t band[FRAME_W * BAND_ROWS] LINE;

static void tell(uint64_t phase) {
    *FAR(GLOBAL(N_OMNI0) + BOX_PHASE) = phase;
    *FAR(GLOBAL(N_OMNI1) + BOX_PHASE) = phase;
}
static void wait_both(uint64_t phase) {
    while (*FAR(GLOBAL(N_OMNI0) + BOX_DONE) != phase) {}
    while (*FAR(GLOBAL(N_OMNI1) + BOX_DONE) != phase) {}
}
static void blocks(uint64_t far, const char* what) {
    int bad = 0, e = 0;
    for (int round = 0; round < 3; ++round) {
        for (int i = 0; i < 8192; ++i) { a_buf[i] = (uint8_t)rnd(); b_buf[i] = 0x5A; }
        e |= link_dma(DMA_PUSH, DIE_CPU, (uint64_t)a_buf, far, NBYTES);
        e |= link_dma(DMA_PULL, DIE_CPU, far, (uint64_t)b_buf, NBYTES);
        for (int i = 0; i < NBYTES; ++i) bad += a_buf[i] != b_buf[i];
        for (int i = NBYTES; i < 8192; ++i) bad += b_buf[i] != 0x5A;
    }
    check(!e && !bad, what);
}

int main(void) {
    if (CSRR(mhartid) != 0) for (;;) __asm__ volatile("wfi");
    puts_("eight dies, from the CPU die\n1 the other package\n");
    check(*LINK_INFO == 0xF0, "links to three dies and to package 2");
    check(link_wait_bell(DIE_AGI) == 0xA610000, "the AGI die is running");
    check((uint32_t)*FAR(GLOBAL(N_GFX0) + 0x40000000ull) == 0x42574701u, "BWGFGPU 0's ID register");
    check((uint32_t)*FAR(GLOBAL(N_GFX1) + 0x40000000ull) == 0x42574701u, "BWGFGPU 1's ID register");
    check(*FAR(GLOBAL(DIE_AGI)) == ~0ull, "a page in this package reads all ones");
    check(link_dma(DMA_PULL, DIE_CPU, GLOBAL(DIE_AGI) + 0x80000000ull, (uint64_t)b_buf, 64) == 1, "and block copies refuse it");
    *LINK_PEND = 0xFF;
    tell(1);

    puts_("2 both packages busy: BriansOmnibus 0 on BriansArch and AGI, 1 on Supercompute\n");
    test_dma();
    *PEER(DIE_AGI, 0x010) = 3;
    test_agi();
    blocks(GLOBAL(N_GFX1) + 0x98000000ull, "blocks to BWGFGPU 1's memory and back");
    blocks(GLOBAL(N_OMNI1) + 0x98000000ull, "blocks to BriansOmnibus 1's memory and back");
    wait_both(1);
    puts_("  ok   both BriansOmnibus dies\n");
    check(link_wait_bell(DIE_CPU) == 0x0B0B0, "a doorbell from package 2, under this die's own number");

    puts_("3 this die on Supercompute and BriansArch while package 2 draws\n");
    *LINK_PEND = 0xFF;                         // the doorbells of package 2's jobs
    tell(2);
    test_sc();
    test_arch();
    wait_both(2);
    for (int i = 0; i < FRAME_W * BAND_ROWS; ++i) band[i] = BAND_PIXEL(i);
    const uint64_t at = FRAME + 4 * FRAME_W * (FRAME_H - BAND_ROWS);
    int e = link_dma(DMA_PUSH, DIE_CPU, (uint64_t)band, GLOBAL(N_GFX0) + at, sizeof band);
    e |= link_dma(DMA_PUSH, DIE_CPU, (uint64_t)band, GLOBAL(N_GFX1) + at, sizeof band);
    check(!e, "this die's pixels put on both screens, through BWGFGPU");
    tell(3);
    wait_both(3);
    puts_("4 interrupt\n");
    test_irq();
    if (errors) fail((uint32_t)errors);
    pass();
    return 0;
}
