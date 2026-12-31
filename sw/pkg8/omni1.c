// BriansOmnibus 1, in the eight-die test: searches on the Supercompute die,
// floating point, and the bottom half of the picture.
#include "../pkg2/pkg2.h"
#include "eight.h"

#define SC(off) REG32(DIE_REG(D_SUPER) + (off))
static uint32_t edge(uint32_t u, int up, uint32_t v, int vp) {
    return u | (up ? 1u << 12 : 0) | v << 16 | (vp ? 1u << 28 : 0);
}
static uint32_t solve(const uint32_t* e, int n, uint32_t vars) {
    SC(0x88) = 0;
    SC(0x98) = 0;
    for (int i = 0; i < 16; ++i) SC(0x9C) = i < n ? e[i] : 0;
    SC(0x80) = vars | 1u << 16;
    SC(0x84) = 0;
    SC(0x88) = 1;
    uint32_t s;
    while (!((s = SC(0x8C)) & 6)) {}
    SC(0x88) = 0;
    return s & 6;
}
static double root(volatile double* x) { double r; __asm__("fsqrt.d %0, %1" : "=f"(r) : "f"(*x)); return r; }

int main(int core) {
    if (core != 0) return 0;
    while (REG64(BOX_PHASE) != 1) {}
    SC(0x00) = 1;
    for (uint32_t n = 0; n < 6; ++n) {
        const uint32_t a = 2 + n, b = 3 + n;
        const uint32_t s[2] = { edge(a, 1, b, 1), edge(a, 1, b, 0) };
        const uint32_t u[4] = { edge(a, 1, b, 1), edge(a, 1, b, 0), edge(a, 0, b, 1), edge(a, 0, b, 0) };
        CHECK(solve(s, 2, b) == 2, 20);
        CHECK(solve(u, 4, b) == 4, 21);
    }
    // the core's floating point: (sqrt(2) * sqrt(3))^2 / 6 - 1 is within a few units in the last place of 0
    volatile double two = 2.0, three = 3.0, six = 6.0;
    const double p = root(&two) * root(&three), d = p * p / six - 1.0;
    CHECK(d < 1e-15 && d > -1e-15 && (long)(p * 1e6) == 2449489, 22);
    puts_("omni1: 12 searches on BriansSupercompute, floating point\n");
    REG64(BOX_DONE) = 1;

    uint64_t c;
    while (REG64(BOX_PHASE) != 2) {}
    do c = REG64(MB1_COLOUR); while (!(c >> 32));
    struct gpu g;
    g_open(&g, D_GFX1);
    g_scene(&g);
    g_draw(&g, DIE(D_GFX0) + FB, (uint32_t)c, H / 2, H / 2);
    g_wait(&g);
    REG64(DIE(D_OMNI0) + MB_HALF_DONE) = 1;
    g_draw(&g, FB, (uint32_t)c, 0, H);
    g_wait(&g);
    CHECK((GFX(D_GFX1, G_IRQ) & 0x26) == 0, 1);
    g_show(&g, FB);
    REG64(BOX_DONE) = 2;
    while (REG64(BOX_PHASE) != 3) {}
    const uint32_t f = GFX(D_GFX1, G_FRAMES);
    while (GFX(D_GFX1, G_FRAMES) < f + 2) {}
    puts_("omni1: done\n");
    REG64(BOX_DONE) = 3;
    finish(0);
}
