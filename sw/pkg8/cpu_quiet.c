// BriansRISCV-256 die with package 1's other three dies switched off: puts a
// picture on screen 0 by itself, as a desktop does.
#define main pkg_test_main
#include "pkg_test.c"
#undef main
#include "eight.h"

#define PAGE   (*PEER(DIE_CPU, 0x07000000))
#define FAR(a) ({ PAGE = (a) & ~0x7FFFFFFull; __asm__ volatile("fence"); PEER(DIE_CPU, 0x08000000 + ((a) & 0x7FFFFFFull)); })
#define FAR32(a) ((volatile uint32_t*)((uintptr_t)FAR((a) & ~4ull) + ((a) & 4)))
#define GFX0(off) (*FAR32(GLOBAL(N_GFX0) + 0x40000000ull + (off)))

static uint32_t frame[FRAME_W * FRAME_H] LINE;

int main(void) {
    if (CSRR(mhartid) != 0) for (;;) __asm__ volatile("wfi");
    puts_("the CPU die and package 2, everything else off\n");
    check(*LINK_INFO == 0x10, "only package 2 is linked");
    check(*PEER(DIE_ARCH, 0) == ~0ull && *PEER(DIE_AGI, 0) == ~0ull, "dies that are off read all ones");
    check(link_dma(DMA_PUSH, DIE_ARCH, (uint64_t)frame, 0, 64) == 1, "a block for a die that is off is refused");
    check(GFX0(0) == 0x42574701u, "BWGFGPU 0 answers");
    for (int i = 0; i < FRAME_W * FRAME_H; ++i) frame[i] = BAND_PIXEL(i);
    check(!link_dma(DMA_PUSH, DIE_CPU, (uint64_t)frame, GLOBAL(N_GFX0) + FRAME, sizeof frame), "frame sent");
    GFX0(0xA0) = (uint32_t)FRAME;                       // SCAN_LO, SCAN_HI, SCAN_DIMS, CTRL
    GFX0(0xA4) = 0;
    GFX0(0xA8) = FRAME_H << 16 | FRAME_W;
    GFX0(0x08) = 4 | 1;
    const uint32_t f = GFX0(0xAC);
    while (GFX0(0xAC) < f + 3) {}
    check(GFX0(0xB0) == 0, "screen on, no underruns");
    while (*FAR(GLOBAL(N_OMNI0) + BOX_DONE) != 1) {}
    if (errors) fail((uint32_t)errors);
    pass();
    return 0;
}
