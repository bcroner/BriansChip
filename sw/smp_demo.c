// Four harts count primes below LIMIT in interleaved slices; hart 0 takes
// periodic timer interrupts meanwhile, combines the counts and prints them.
#include "brv.h"

#define LIMIT 3000u
#define TICK  2000u

static volatile uint64_t partial[NUM_HARTS];
static volatile uint64_t done[NUM_HARTS];
static volatile uint64_t ticks;

static int is_prime(uint32_t n) {
    if (n < 2) return 0;
    for (uint32_t d = 2; d * d <= n; ++d)
        if (n % d == 0) return 0;
    return 1;
}

__attribute__((interrupt("machine"), aligned(4))) static void on_trap(void) {
    uint64_t cause = CSRR(mcause);
    if ((int64_t)cause < 0 && (cause & 63) == 7) {
        ++ticks;
        *MTIMECMP(0) = *MTIME + TICK;
    } else {
        fail(100);
    }
}

int main(uint64_t hart) {
    if (hart == 0) {
        CSRW(mtvec, (uint64_t)&on_trap);
        *MTIMECMP(0) = *MTIME + TICK;
        CSRS(mie, 1u << 7);
        CSRS(mstatus, 1u << 3);
    }
    uint64_t n = 0;
    for (uint32_t i = (uint32_t)hart; i < LIMIT; i += NUM_HARTS) n += is_prime(i);
    partial[hart] = n;
    done[hart] = 1;
    if (hart != 0) for (;;) {}

    for (int h = 1; h < NUM_HARTS; ++h) while (!done[h]) {}
    CSRC(mstatus, 1u << 3);
    uint64_t total = 0;
    for (int h = 0; h < NUM_HARTS; ++h) total += partial[h];
    puts_("primes below 3000: "); putu(total);
    puts_("  (per hart:"); for (int h = 0; h < NUM_HARTS; ++h) { putc_(' '); putu(partial[h]); }
    puts_(")  timer ticks: "); putu(ticks); puts_("\n");
    if (total != 430 || ticks == 0) fail(1);
    pass();
}
