// AGI die firmware for the eight-die test: BriansBonerCores' sw/pkg_agi.c, and
// answers to package 2, whose doorbells arrive under this die's own number.
#include "brv.h"
#include "agi.h"
#include "link.h"
#include "eight.h"

static volatile uint64_t shared[8] __attribute__((aligned(64)));
static volatile uint64_t reply[8] __attribute__((aligned(64)));

int main(void) {
    if (CSRR(mhartid) != 0) for (;;) __asm__ volatile("wfi");
    *LINK_BELL(DIE_CPU) = 0xA610000;
    uint64_t count = 0;
    for (;;) {
        uint64_t p = *AGI_IRQ_PEND;
        if (p) {
            *AGI_IRQ_PEND = p;
            *LINK_BELL(DIE_CPU) = 0xD0000 | p;
        }
        if (*LINK_PEND & 1) {
            *LINK_PEND = 1;
            volatile uint64_t* q = (volatile uint64_t*)*LINK_MBOX(DIE_CPU);
            shared[0] = 0;
            for (int i = 0; i < 8; ++i) shared[0] += q[i];
            q[8] = shared[0];
            __asm__ volatile("fence");
            *LINK_BELL(DIE_CPU) = shared[0];
        }
        if (*LINK_PEND & 2) {                                 // a pointer from BriansOmnibus 0
            *LINK_PEND = 2;
            volatile uint64_t* q = (volatile uint64_t*)*LINK_MBOX(DIE_AGI);
            uint64_t s = 0;
            for (int i = 0; i < 8; ++i) s += q[i];
            reply[0] = s;
            reply[1] = ++count;
            // one line, straight into the other package's memory
            if (link_dma(DMA_PUSH, DIE_CPU, (uint64_t)reply, GLOBAL(N_OMNI0) + BOX_AGI, 16)) fail(1);
        }
    }
}
