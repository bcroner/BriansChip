// The BriansArch die's own CPU: reads a BWGFGPU register in the other package and
// leaves a message in BriansOmnibus 0's memory. The rest of the die is driven from package 2.
#include "pkg2.h"
int main(void) {
    uint64_t h; __asm__ volatile("csrr %0, mhartid" : "=r"(h));
    if (h == 0) {
        REG64(DIE(D_OMNI0) + MB_ARCH_GFXID) = GFX(D_GFX0, G_ID);
        BARRIER();
        REG64(DIE(D_OMNI0) + MB_ARCH_HELLO) = ARCH_HELLO_VALUE;
    }
    for (;;) __asm__ volatile("wfi");
}
