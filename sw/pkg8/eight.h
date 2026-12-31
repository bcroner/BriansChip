// The eight-die test's shared numbers (docs/PACKAGE2.md). Plain values only: the
// package 1 programs use bcroner/BriansBonerCores' headers, the package 2 ones pkg2/pkg2.h.
#pragma once
#define GLOBAL(d)      ((1ull << 47) | ((uint64_t)(d) << 44))
#define N_OMNI0 4
#define N_OMNI1 5
#define N_GFX0  6
#define N_GFX1  7
// mailboxes, at the same address in both BriansOmnibus dies' memories
#define BOX            0x88001000ull
#define BOX_PHASE      (BOX + 0x00)      // from the CPU die: 1 start, 2 draw, 3 finish
#define BOX_AGI        (BOX + 0x40)      // from the AGI die: {answer, count}
#define BOX_DONE       (BOX + 0x80)      // this die's last finished phase; the CPU die reads it
#define BLOCK          0x88010000ull     // scratch for block copies
#define AGI_BUF(n)     (0x91000000ull + 0x10000ull * (n))      // in the AGI die's memory
#define FRAME          0x90000000ull     // in a BWGFGPU die's memory
#define FRAME_W        64
#define FRAME_H        48
#define BAND_ROWS      4                 // the bottom rows come from the CPU die
#define BAND_STEP      0x010305u
#define BAND_PIXEL(i)  (0xFF000000u | ((0x204060u + BAND_STEP * (uint32_t)(i)) & 0xFFFFFFu))
