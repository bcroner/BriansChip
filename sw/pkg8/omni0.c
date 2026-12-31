// BriansOmnibus 0, in the eight-die test: NAND programs on BriansArch, blocks
// and doorbells to the AGI die, then the top half of the picture.
#include "../pkg2/pkg2.h"
#include "eight.h"

static uint32_t seed = 88172645u;
static uint32_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static uint64_t rnd64(void) { return (uint64_t)rnd() << 32 | rnd(); }

// One 256-gate program, in the layout of BriansArch's units (BriansBonerCores rtl/pkg/arch_die.sv)
typedef struct { uint64_t w[4]; } beat_t;
static beat_t prog[512] __attribute__((aligned(64)));
static uint64_t res[8] __attribute__((aligned(64)));
static uint8_t want[256];
static void make_prog(void) {
    static uint8_t L[256], R[256];
    static uint16_t D[256];
    for (int g = 0; g < 256; ++g) {
        const uint64_t l = rnd64(), r = rnd64(), wb = rnd64(), ip = rnd64();
        D[g] = (uint16_t)rnd(); L[g] = l & 15; R[g] = r & 15;
        prog[g]       = (beat_t){{42, l, r, wb}};
        prog[256 + g] = (beat_t){{ip, wb & ~15ull, 0xFFFF0000ull | D[g], 0}};
    }
    for (int g = 0; g < 128; ++g) want[g] = !((D[g] >> L[g]) & (D[g] >> R[g]) & 1);
    for (int base = 0, n = 128; n > 1; base += n, n /= 2)
        for (int i = 0; i < n / 2; ++i) want[base + n + i] = !(want[base + 2 * i] & want[base + 2 * i + 1]);
    want[255] = !(want[254] & (D[255] >> R[255]) & 1);
}
static uint32_t arch_job(int unit) {
    make_prog();
    CHECK(!copy(DIE(D_ARCH) + ((uint64_t)unit << 14), (uint64_t)prog, sizeof prog), 10);
    const uint64_t bit = 1ull << unit;
    while (!(REG64(DIE_REG(D_ARCH) + 8) & bit)) {}
    CHECK(!copy((uint64_t)res, DIE(D_ARCH) + 0x1000000ull + 64ull * unit, 64), 11);
    REG64(DIE_REG(D_ARCH) + 8) = bit;
    int bad = !(res[4] & 1);
    for (int g = 0; g < 256; ++g) bad += ((res[g / 64] >> (g % 64)) & 1) != want[g];
    CHECK(!bad, 12);
    return (uint32_t)res[0];
}

static volatile uint32_t arrived;
int main(int core) {
    static uint64_t tx[640] __attribute__((aligned(64))), rx[640] __attribute__((aligned(64)));
    if (core != 0) {                             // wait in the caches for the AGI die's first line
        while (REG64(BOX_AGI + 8) == 0) {}
        __atomic_fetch_add(&arrived, 1, __ATOMIC_SEQ_CST);
        return 0;
    }
    while (REG64(BOX_PHASE) != 1) {}
    uint32_t mix = 0;
    for (uint64_t n = 1; n <= 4; ++n) {
        mix += arch_job((int)(n & 1) * 0x11);     // units (0, 0) and (1, 1); the CPU die uses the other two
        for (int i = 0; i < 640; ++i) { tx[i] = rnd64(); rx[i] = 0x5A5A5A5A5A5A5A5Aull; }
        const uint32_t bytes = 4096 + 40;
        CHECK(!copy(DIE(D_AGI) + AGI_BUF(n), (uint64_t)tx, bytes), 13);
        uint64_t sum = 0;
        for (int i = 0; i < 8; ++i) sum += tx[i];
        REG64(DIE_BELL(D_AGI)) = AGI_BUF(n);
        while (REG64(BOX_AGI + 8) != n) {}
        CHECK(REG64(BOX_AGI) == sum, 14);
        CHECK(!copy((uint64_t)rx, DIE(D_AGI) + AGI_BUF(n), bytes), 15);
        for (int i = 0; i < 640; ++i) CHECK(rx[i] == (i < 517 ? tx[i] : 0x5A5A5A5A5A5A5A5Aull), 16);
    }
    while (__atomic_load_n(&arrived, __ATOMIC_SEQ_CST) != 3) {}
    CHECK((REG64(DIE_REG(D_AGI)) & 0xFFFF) == 256, 17);                     // its INFO register
    CHECK(REG64(DIE_REG(D_ARCH) + 0x1000) == ~0ull, 18);                    // no such register
    CHECK(copy(DIE(D_AGI) + AGI_BUF(0) + 8, (uint64_t)tx, 64) == 1, 19);    // unaligned
    puts_("omni0: 4 NAND programs on BriansArch, 4 blocks to the AGI die and back, 4 answers\n");
    REG64(DIE_BELL(D_CPU)) = 0x0B0B0;
    REG64(BOX_DONE) = 1;

    while (REG64(BOX_PHASE) != 2) {}
    const uint32_t colour = 0xFF000000u | (mix & 0xFFFFFF);
    REG64(DIE(D_OMNI1) + MB1_COLOUR) = 1ull << 32 | colour;
    struct gpu g;
    g_open(&g, D_GFX0);
    g_scene(&g);
    g_draw(&g, FB, colour, 0, H / 2);
    g_wait(&g);
    while (REG64(MB_HALF_DONE) != 1) {}
    CHECK((GFX(D_GFX0, G_IRQ) & 0x26) == 0, 4);
    g_show(&g, FB);
    REG64(BOX_DONE) = 2;
    while (REG64(BOX_PHASE) != 3) {}
    const uint32_t f = GFX(D_GFX0, G_FRAMES);
    while (GFX(D_GFX0, G_FRAMES) < f + 2) {}
    CHECK(GFX(D_GFX0, G_UNDERRUN) == 0 && GFX(D_GFX1, G_UNDERRUN) == 0, 5);
    puts_("omni0: done\n");
    REG64(BOX_DONE) = 3;
    finish(0);
}
