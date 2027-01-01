// This chip as a device on a BriansSupercompute board: the program that
// answers the host over the PCIe endpoint's mailbox (rtl/chip/pcie_ep.sv).
//
// The host leaves a word in HOST_MBOX, which raises PLIC source 3; the handler
// reads it, does what it asks and answers in EP_MBOX, which clears the
// interrupt. The top byte of the word is the command:
//
//   0xA1 PEEK  answer the doubleword this chip's CPU reads at RAM_BASE + arg
//              (what the host put there through the endpoint's BAR)
//   0xA2 POKE  store PCIE_BOARD_PAT(arg) at RAM_BASE + arg and answer it
//              (for the host to read back through the BAR)
//   0xAF DONE  answer (interrupts taken << 32) | the endpoint's count of BAR
//              accesses, then end this chip's run
//   else       answer the word plus one (what the host's driver checks on probe)
//
// BriansSupercompute's tb/tb_board.cpp runs this against that package's host
// cluster and root complex, the two packages' RTL joined at the link.
// `make pcie-board-sw` builds it; on this chip alone it would wait for ever.
#include "brv.h"

#define EP(o)      ((volatile uint64_t*)(0x21000000UL + (o)))
#define EP_HOST    0x00
#define EP_ANSWER  0x08
#define EP_STATUS  0x10
#define EP_COUNT   0x18
#define PLIC       0x0C000000UL
#define PLIC_SRC   3
#define RAM_BASE   0x80000000UL
#define PCIE_BOARD_PAT(off) (0xC41B0A2D00000000UL ^ ((off) * 0x9E3779B97F4A7C15UL))

static volatile uint64_t irqs, finished;

__attribute__((interrupt("machine"), aligned(4))) static void on_external(void) {
    const uint32_t id = *(volatile uint32_t*)(PLIC + 0x200004);      /* claim */
    if (id == PLIC_SRC) {
        const uint64_t cmd = *EP(EP_HOST), arg = cmd & 0x00FFFFFFFFFFFFFFUL;
        uint64_t ans;
        irqs++;
        switch (cmd >> 56) {
            case 0xA1: ans = *(volatile uint64_t*)(RAM_BASE + arg); break;
            case 0xA2: ans = PCIE_BOARD_PAT(arg); *(volatile uint64_t*)(RAM_BASE + arg) = ans; break;
            case 0xAF: ans = (irqs << 32) | (*EP(EP_COUNT) & 0xFFFFFFFFUL); finished = 1; break;
            default:   ans = cmd + 1; break;
        }
        *EP(EP_ANSWER) = ans;                                        /* answers, and drops the interrupt */
    }
    *(volatile uint32_t*)(PLIC + 0x200004) = id;                     /* complete */
}

int main(uint64_t hart) {
    if (hart != 0) for (;;) __asm__ volatile("wfi");
    CSRW(mtvec, on_external);
    *(volatile uint32_t*)(PLIC + 4 * PLIC_SRC) = 1;                  /* priority */
    *(volatile uint32_t*)(PLIC + 0x2000) = 1u << PLIC_SRC;           /* enable, context 0: hart 0 M mode */
    *(volatile uint32_t*)(PLIC + 0x200000) = 0;                      /* threshold */
    CSRW(mie, 0x800);                                                /* MEIE */
    __asm__ volatile("csrsi mstatus, 8");
    puts_("chip: endpoint ready\n");
    while (!finished) __asm__ volatile("wfi");
    __asm__ volatile("csrci mstatus, 8");
    puts_("chip: answered ");
    putu(irqs);
    puts_(" host words, the host moved ");
    putu(*EP(EP_COUNT));
    puts_(" doublewords through the BAR\n");
    pass();
}
