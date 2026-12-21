// Minimal bare-metal support for the BriansRISCV cluster.
#pragma once
#include <stdint.h>

#define NUM_HARTS 4
#define UART_THR  ((volatile uint8_t*)0x10000000UL)
#define UART_LSR  ((volatile uint8_t*)0x10000005UL)
#define FINISHER  ((volatile uint32_t*)0x00100000UL)
#define MTIME     ((volatile uint64_t*)0x0200BFF8UL)
#define MTIMECMP(h) ((volatile uint64_t*)(0x02004000UL + 8UL * (h)))

static inline void putc_(char c) { while (!(*UART_LSR & 0x20)) {} *UART_THR = (uint8_t)c; }
static inline void puts_(const char* s) { while (*s) putc_(*s++); }
static inline void putu(uint64_t v) {
    char b[21]; int i = 20; b[i] = 0;
    do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
    puts_(&b[i]);
}
static inline void pass(void) { *FINISHER = 0x5555; for (;;) {} }
static inline void fail(uint32_t code) { *FINISHER = (code << 16) | 0x3333; for (;;) {} }
#define CSRR(n) ({ uint64_t v_; __asm__ volatile("csrr %0, " #n : "=r"(v_)); v_; })
#define CSRW(n, v) __asm__ volatile("csrw " #n ", %0" :: "r"((uint64_t)(v)))
#define CSRS(n, v) __asm__ volatile("csrs " #n ", %0" :: "r"((uint64_t)(v)))
#define CSRC(n, v) __asm__ volatile("csrc " #n ", %0" :: "r"((uint64_t)(v)))
