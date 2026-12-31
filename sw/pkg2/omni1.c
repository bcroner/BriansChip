// BriansOmnibus 1: answers messages, draws the bottom half of the shared picture
// on BWGFGPU 1 straight into BWGFGPU 0's memory, then draws the whole picture
// alone and shows it on screen 1. The testbench checks the two screens match.
#include "pkg2.h"
int main(int core) {
    if (core != 0) return 0;
    for (uint64_t i = 1; i <= 32; ++i) {
        while (REG64(MB1_PING) != i) {}
        REG64(DIE(D_OMNI0) + MB_PONG) = i * 3;
    }
    for (volatile int i = 0; i < 200; ++i) {}       // let the other die's cores settle into their caches
    REG64(DIE(D_OMNI0) + MB_GO) = 0x600D;
    uint64_t c;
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
    REG64(DIE(D_OMNI0) + MB_SOLO_DONE) = 1;
    puts_("omni1: done\n");
    finish(0);
}
