// BriansOmnibus 0: runs the show. In order:
//   1. finds both BWGFGPUs and the BriansArch die,
//   2. passes messages back and forth with BriansOmnibus 1,
//   3. all four cores wait, from their caches, for one write from the other CPU die,
//   4. checks the message the BriansArch die sent across the package link,
//   5. sends general computing to BriansArch: a 64-bit addition on its NAND gates,
//   6. uses the answer as the background colour, draws the top half of the
//      picture on BWGFGPU 0 while BriansOmnibus 1 and BWGFGPU 1 draw the bottom half
//      into the same frame, and puts it on screen 0.
#include "pkg2.h"
#include "../brc.h"

static volatile uint32_t arrived;

// BriansArch, seen from here
#define ARCH(p) ((volatile __typeof__(*(p))*)(DIE(D_ARCH) + (uint64_t)(uintptr_t)(p)))
struct job { uint64_t group, cfg, count, units, a, b, map, result; };

static uint64_t arch_add(void) {
    const volatile uint64_t* blob = ARCH((uint64_t*)0x90000000ul);      // left by the testbench (tb_chip.cpp's job table)
    CHECK(blob[0] == 0x42524E4348495021ull, 20);
    const volatile struct job* J = (const volatile struct job*)(blob + 2);
    const uint64_t g = J->group, mask = 1ull << g, units = J->units, res = J->result, map = J->map;
    *ARCH(GPU_CLK_EN(0)) = mask;
    *ARCH(GPU_RESET(0))  = ~mask;
    *ARCH(GPU_PID) = 7;
    *ARCH(GWIN(g, GROUP_PIDREG)) = 7;
    CHECK(*ARCH(GWIN(g, GROUP_PIDREG)) == 7, 21);
    *ARCH(DMA_SRC(0)) = J->cfg; *ARCH(DMA_COUNT(0)) = J->count; *ARCH(DMA_GROUP(0)) = g; *ARCH(DMA_PID(0)) = 7;
    *ARCH(DMA_CTRL(0)) = DMA_START_LOAD;
    while (!(*ARCH(DMA_CTRL(0)) & 2)) {}
    while (!(*ARCH(GPU_DONE(0)) & mask)) {}
    *ARCH(GWIN(g, GROUP_GO)) = 1;
    while (!(*ARCH(GPU_DONE(0)) & mask)) {}
    *ARCH(DMA_RD(0)) = 0x800; *ARCH(DMA_RUN(0)) = 8; *ARCH(DMA_STRIDE(0)) = 0x10000;
    *ARCH(DMA_COUNT(0)) = 8 * units; *ARCH(DMA_DST(0)) = res;
    *ARCH(DMA_CTRL(0)) = DMA_START_BACK;
    while (!(*ARCH(DMA_CTRL(0)) & 2)) {}
    uint64_t sum = 0;
    for (int i = 0; i < 64; ++i) {
        const uint32_t m = REG32(DIE(D_ARCH) + map + 4 * i), u = m >> 16, k = m & 0xFFFF;
        sum |= (uint64_t)((REG32(DIE(D_ARCH) + res + 4 * (u * 8 + k / 32)) >> (k % 32)) & 1) << i;
    }
    *ARCH(GPU_RESET(0))  = ~0ull;                    // done: reset it and stop its clock
    *ARCH(GPU_CLK_EN(0)) = 0;
    CHECK(sum == J->a + J->b, 22);
    return sum;
}

// Blocks to and from another die's memory, whose own copy a core here has cached
static void blocks(int die, uint32_t bytes) {
    static uint64_t a[96] __attribute__((aligned(64))), b[96] __attribute__((aligned(64)));
    static uint64_t x = 99;
    for (int round = 0; round < 2; ++round) {
        for (int i = 0; i < 96; ++i) { a[i] = x = x * 6364136223846793005ull + 1442695040888963407ull; b[i] = ~0ull; }
        CHECK(!copy(DIE(die) + 0x98000000ull, (uint64_t)a, bytes), 30);
        CHECK(REG64(DIE(die) + 0x98000000ull + 8) == a[1], 31);
        CHECK(!copy((uint64_t)b, DIE(die) + 0x98000000ull, bytes), 32);
        for (uint32_t i = 0; i < 96; ++i) CHECK(b[i] == (8 * i < bytes ? a[i] : ~0ull), 33);
    }
}

int main(int core) {
    // every core reads the flag into its cache and keeps reading it there
    if (core != 0) {
        while (REG64(MB_GO) != 0x600D) {}
        __atomic_fetch_add(&arrived, 1, __ATOMIC_SEQ_CST);
        return 0;
    }
    CHECK(GFX(D_GFX0, G_ID) == GFX_ID_VALUE && GFX(D_GFX1, G_ID) == GFX_ID_VALUE, 1);
    const uint64_t info = *ARCH(GPU_INFO);
    CHECK((info & 0xFFFF) >= 1 && (info >> 32) >= 1, 2);
    puts_("omni0: both BWGFGPUs and BriansArch found\n");

    for (uint64_t i = 1; i <= 32; ++i) {
        REG64(DIE(D_OMNI1) + MB1_PING) = i;
        while (REG64(MB_PONG) != i * 3) {}
    }
    while (REG64(MB_GO) != 0x600D) {}
    while (__atomic_load_n(&arrived, __ATOMIC_SEQ_CST) != 3) {}
    puts_("omni0: 32 messages each way with omni1; 4 cores saw its write\n");

    while (REG64(MB_ARCH_HELLO) != ARCH_HELLO_VALUE) {}
    CHECK(REG64(MB_ARCH_GFXID) == GFX_ID_VALUE, 3);
    puts_("omni0: message from package 1 received\n");

    blocks(D_ARCH, 640);
    blocks(D_OMNI1, 456);
    blocks(D_GFX1, 72);
    CHECK(copy(DIE(D_ARCH) + 0x98000004ull, 0x98000000ull, 64) == 1 && copy(0x1000, 0x98000000ull, 64) == 1, 34);
    puts_("omni0: blocks copied to three dies and back\n");

    const uint64_t sum = arch_add();
    puts_("omni0: BriansArch computed "); puthex(sum); puts_("\n");

    const uint32_t colour = 0xFF000000u | (uint32_t)(sum & 0xFFFFFF);
    REG64(DIE(D_OMNI1) + MB1_COLOUR) = 1ull << 32 | colour;
    struct gpu g;
    g_open(&g, D_GFX0);
    g_scene(&g);
    g_draw(&g, FB, colour, 0, H / 2);
    g_wait(&g);
    while (REG64(MB_HALF_DONE) != 1) {}
    CHECK((GFX(D_GFX0, G_IRQ) & 0x26) == 0, 4);
    g_show(&g, FB);
    while (REG64(MB_SOLO_DONE) != 1) {}
    while (GFX(D_GFX0, G_FRAMES) < 2 || GFX(D_GFX1, G_FRAMES) < 2) {}
    CHECK(GFX(D_GFX0, G_UNDERRUN) == 0 && GFX(D_GFX1, G_UNDERRUN) == 0, 5);
    puts_("omni0: both screens on\n");
    finish(0);
}
