// Programming the two-package system (docs/PACKAGE2.md).
#pragma once
#include <stdint.h>

// ---- other dies: add DIE(d) to a local address
enum { D_CPU, D_AGI, D_SUPER, D_ARCH, D_OMNI0, D_OMNI1, D_GFX0, D_GFX1 };
#define DIE(d)      ((1ull << 47) | ((uint64_t)(d) << 44))
// package 1, bcroner/BriansBonerCores: a die's accelerator registers, and its doorbell
#define DIE_REG(d)  (DIE(d) | 1ull << 42)
#define DIE_BELL(d) (DIE(d) | 2ull << 42)
#define REG32(a)    (*(volatile uint32_t*)(uintptr_t)(a))
#define REG64(a)    (*(volatile uint64_t*)(uintptr_t)(a))
#define BARRIER()   __asm__ volatile("fence rw, rw" ::: "memory")

// ---- this BriansOmnibus die's copy engine (rtl/pkg2/pkg_dma.sv); one user at a time
static inline uint64_t hart(void) { uint64_t h; __asm__ volatile("csrr %0, mhartid" : "=r"(h)); return h; }
#define COPY(off)   REG64(DIE_REG(D_OMNI0 + (hart() >> 2)) + (off))
static inline void copy_start(uint64_t dst, uint64_t src, uint32_t bytes) {
    BARRIER();
    COPY(0x00) = src; COPY(0x08) = dst; COPY(0x10) = bytes; COPY(0x18) = 1;
}
// 0, or 1 if the engine refused
static inline int copy_wait(void) {
    uint64_t s;
    while (!((s = COPY(0x18)) & 2)) {}
    BARRIER();
    return (int)(s >> 2) & 1;
}
static inline int copy(uint64_t dst, uint64_t src, uint32_t bytes) { copy_start(dst, src, bytes); return copy_wait(); }

// ---- BWGFGPU registers and commands (docs/PROGRAMMING.md in bcroner/BWGFGPU)
#define GFX(d, off) REG32(DIE(d) + 0x40000000ull + (off))
enum { G_ID = 0x00, G_CTRL = 0x08, G_IRQ = 0x0C, G_RING_LO = 0x20, G_RING_HI = 0x24, G_RING_SIZE = 0x28, G_RING_TAIL = 0x30,
       G_FENCE = 0x40, G_FB_LO = 0x50, G_FB_HI = 0x54, G_FB_DIMS = 0x58, G_SCAN_LO = 0xA0, G_SCAN_HI = 0xA4, G_SCAN_DIMS = 0xA8,
       G_FRAMES = 0xAC, G_UNDERRUN = 0xB0 };
#define GFX_ID_VALUE 0x42574701u
#define CMD(op, words, flags, imm) (((uint64_t)(op) << 56) | ((uint64_t)(words) << 48) | ((uint64_t)(flags) << 32) | (uint32_t)(imm))
enum { C_FENCE = 1, C_LOAD = 2, C_MESH = 4, C_DRAW = 6, C_WINDOW = 9, C_CLEAR = 10, C_TARGET = 11 };

// ---- this BriansOmnibus die
#define UART        (*(volatile uint8_t*)0x10000000ul)
#define FINISHER    REG32(0x100000ul)
static inline void puts_(const char* s) { while (*s) UART = (uint8_t)*s++; }
static inline void puthex(uint64_t v) { for (int i = 60; i >= 0; i -= 4) UART = (uint8_t)"0123456789abcdef"[(v >> i) & 15]; }
static inline void finish(uint32_t code) {
    BARRIER();
    FINISHER = code ? (code << 16) | 0x3333 : 0x5555;
    for (;;) __asm__ volatile("wfi");
}
#define CHECK(c, code) do { if (!(c)) { puts_("FAIL: " #c "\n"); finish(code); } } while (0)

// ---- mailboxes, in BriansOmnibus 0's memory (local there, DIE(D_OMNI0) + ... elsewhere)
#define MB              0x88000000ull
#define MB_PONG         (MB + 0x00)     // OMNI1 -> OMNI0
#define MB_GO           (MB + 0x40)     // OMNI1 -> all four OMNI0 cores
#define MB_ARCH_HELLO   (MB + 0x80)     // BriansArch die -> OMNI0
#define MB_ARCH_GFXID   (MB + 0x88)     // what the BriansArch die read from BWGFGPU 0
#define MB_HALF_DONE    (MB + 0xC0)     // OMNI1: its half of the picture is drawn
#define MB_SOLO_DONE    (MB + 0xC8)
// in BriansOmnibus 1's memory
#define MB1_PING        (MB + 0x00)     // OMNI0 -> OMNI1
#define MB1_COLOUR      (MB + 0x40)     // background colour; bit 32 = valid
#define ARCH_HELLO_VALUE 0x4152434821ull

// ---- the picture
#define W   64
#define H   48
#define FB        0x90000000ull         // in a BWGFGPU die's memory
#define GFX_RING  0xA0000000ull
#define GFX_VBO   0xA0010000ull

// One GPU, driven by one CPU. The ring and the mesh are in the GPU's own memory.
struct gpu { int die; uint32_t tail, fence; };
static inline void g_put(struct gpu* g, uint64_t w) { REG64(DIE(g->die) + GFX_RING + 8 * (g->tail++ & 255)) = w; }

static inline void g_open(struct gpu* g, int die) {
    g->die = die; g->tail = 0; g->fence = 0;
    GFX(die, G_RING_LO) = (uint32_t)GFX_RING; GFX(die, G_RING_HI) = 0; GFX(die, G_RING_SIZE) = 256;
    GFX(die, G_CTRL) = 1;
}
static inline void g_wait(struct gpu* g) {
    g_put(g, CMD(C_FENCE, 0, 0, ++g->fence));
    GFX(g->die, G_RING_TAIL) = g->tail;
    while (GFX(g->die, G_FENCE) != g->fence) {}
}
// Two triangles that overlap in depth, loaded into the GPU's scratchpad
static inline void g_scene(struct gpu* g) {
    static const uint16_t p[6][3] = {{6, 4, 0x3000}, {58, 10, 0x3000}, {20, 44, 0x3000}, {60, 2, 0x2000}, {62, 46, 0x5000}, {10, 30, 0x2000}};
    static const uint32_t c[6] = {0xFF3020F0, 0xFF3020F0, 0xFF3020F0, 0xFF20E040, 0xFF20E040, 0xFF20E040};
    for (int i = 0; i < 6; ++i) {
        REG64(DIE(g->die) + GFX_VBO + 16 * i)     = p[i][0] | (uint64_t)p[i][1] << 16 | (uint64_t)p[i][2] << 32;
        REG64(DIE(g->die) + GFX_VBO + 16 * i + 8) = (uint64_t)c[i] << 32;
    }
    g_put(g, CMD(C_LOAD, 2, 0, 0)); g_put(g, GFX_VBO); g_put(g, 96);
    g_put(g, CMD(C_MESH, 2, 0, 0)); g_put(g, 0);       g_put(g, 2);
}
// Draws rows y0 .. y0 + rows - 1 of the scene into the frame at target (local or global address)
static inline void g_draw(struct gpu* g, uint64_t target, uint32_t background, uint64_t y0, uint64_t rows) {
    g_put(g, CMD(C_TARGET, 2, 0, 0)); g_put(g, target); g_put(g, (uint64_t)H << 16 | W);
    g_put(g, CMD(C_WINDOW, 1, 0, 0)); g_put(g, rows << 48 | (uint64_t)W << 32 | y0 << 16);
    g_put(g, CMD(C_CLEAR, 0, 7, background));
    g_put(g, CMD(C_DRAW, 2, 0, 0));   g_put(g, 0);     g_put(g, 1);
}
static inline void g_show(struct gpu* g, uint64_t frame) {
    GFX(g->die, G_SCAN_LO) = (uint32_t)frame; GFX(g->die, G_SCAN_HI) = (uint32_t)(frame >> 32);
    GFX(g->die, G_SCAN_DIMS) = H << 16 | W;
    GFX(g->die, G_CTRL) = 1 | 4;
}
