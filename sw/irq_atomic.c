// Interrupts against memory operations in flight. Four harts, each with a
// machine timer interrupt every few thousand cycles, use atomics, a ticket lock
// (the one Linux uses) and plain stores. An interrupt must fall before or
// after each of them, never so that memory performs one and the hart then
// runs it again: an AMOADD done twice takes two tickets and the lock hangs.
#include "brv.h"

#define ROUNDS 150

static volatile uint64_t own[NUM_HARTS][8] __attribute__((aligned(64)));   /* one line per hart */
static volatile uint64_t llsc, guarded, done, replays;
static volatile uint32_t lock;
static volatile uint64_t ticks[NUM_HARTS];

extern char store_pc[];

__attribute__((interrupt("machine"), aligned(4))) static void on_timer(void) {
    const uint64_t h = CSRR(mhartid);
    /* own[h][2] = the value the interrupted store is about to write */
    if (CSRR(mepc) == (uint64_t)store_pc && own[h][1] == own[h][2]) __atomic_fetch_add(&replays, 1, __ATOMIC_RELAXED);
    ticks[h]++;
    *MTIMECMP(h) = *MTIME + 3000 + (ticks[h] * 37) % 1511;
}

static void ticket_lock(void) {
    const uint32_t v = __atomic_fetch_add(&lock, 0x10000, __ATOMIC_ACQUIRE);
    while ((lock & 0xFFFF) != (v >> 16)) {}
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
}
static void ticket_unlock(void) {
    volatile uint16_t* owner = (volatile uint16_t*)&lock;
    __atomic_thread_fence(__ATOMIC_RELEASE);
    *owner = (uint16_t)(*owner + 1);
}

int main(void) {
    const uint64_t h = CSRR(mhartid);
    CSRW(mtvec, on_timer);
    *MTIMECMP(h) = *MTIME + 1000;
    CSRW(mie, 0x80);
    __asm__ volatile("csrsi mstatus, 8");
    for (uint64_t i = 1; i <= ROUNDS; ++i) {
        __atomic_fetch_add(&own[h][0], 1, __ATOMIC_RELAXED);
        uint64_t t;
        __asm__ volatile("1: lr.d %0, %1\n addi %0, %0, 1\n sc.d %0, %0, %1\n bnez %0, 1b" : "=&r"(t), "+A"(llsc));
        own[h][2] = i;
        if (h == 0) __asm__ volatile(".globl store_pc\nstore_pc: sd %1, %0" : "=m"(own[0][1]) : "r"(i));
        ticket_lock();
        guarded = guarded + 1;
        ticket_unlock();
    }
    __asm__ volatile("csrci mstatus, 8");
    __atomic_fetch_add(&done, 1, __ATOMIC_SEQ_CST);
    if (h != 0) for (;;) {}
    while (done != NUM_HARTS) {}
    for (int k = 0; k < NUM_HARTS; ++k) {
        if (own[k][0] != ROUNDS) fail(1);
        if (ticks[k] == 0) fail(2);
    }
    if (llsc != NUM_HARTS * ROUNDS) fail(3);
    if (guarded != NUM_HARTS * ROUNDS) fail(4);
    if (replays) fail(5);
    puts_("irq_atomic: atomics, a ticket lock and stores under timer interrupts on 4 harts\n");
    pass();
    return 0;
}
