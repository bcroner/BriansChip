// Both BriansOmnibus dies in the quiet test: one look at dies that are off, then nothing.
#include "../pkg2/pkg2.h"
#include "eight.h"
// A load through a page table that lies above the first 4 GB of addresses
static uint64_t far_page_table(void) {
    volatile uint64_t* root = (volatile uint64_t*)0x400000000ull;               // 14 GB into this die's 32 GB
    volatile uint64_t* word = (volatile uint64_t*)0x440000100ull;
    *word = 0x1234567890ABCDEFull;
    root[5] = (0x440000000ull >> 12) << 10 | 0xC7;                              // 1 GB page: V R W A D, at 0x1_4000_0000
    uint64_t v;
    __asm__ volatile("csrw pmpaddr0, %0\n csrw pmpcfg0, %1" :: "r"(~0ull), "r"(0x0Full));      // S mode may use all memory
    __asm__ volatile("sfence.vma\n csrw satp, %1\n sfence.vma\n csrs mstatus, %2\n"      // MPRV with MPP = S: loads are translated
                     "ld %0, 0(%3)\n csrc mstatus, %2\n csrw satp, zero\n sfence.vma"
                     : "=&r"(v) : "r"(8ull << 60 | 0x400000000ull >> 12), "r"(1ull << 17 | 1ull << 11), "r"(0x140000100ull) : "memory");
    return v;
}
int main(int core) {
    if (core != 0) return 0;
    CHECK(REG64(DIE_REG(D_ARCH)) == ~0ull && REG64(DIE_REG(D_SUPER)) == ~0ull, 1);
    REG64(DIE_BELL(D_AGI)) = 1;                         // must not hang
    CHECK(far_page_table() == 0x1234567890ABCDEFull, 2);
    REG64(BOX_DONE) = 1;
    finish(0);
}
