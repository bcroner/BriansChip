// BriansChip GPU controller registers (rtl/chip/gpu_ctrl.sv).
#pragma once
#include <stdint.h>

#define GPU_REGS      0x20000000UL
#define GPU_WIN       0x10000000000UL
#define GREG(off)     ((volatile uint64_t*)(GPU_REGS + (off)))
#define GPU_INFO      GREG(0x000)
#define GPU_PID       GREG(0x008)
#define GPU_CLK_EN(k) GREG(0x100 + 8 * (k))
#define GPU_RESET(k)  GREG(0x200 + 8 * (k))
#define GPU_DONE(k)   GREG(0x300 + 8 * (k))
#define GPU_IRQ_EN(k) GREG(0x400 + 8 * (k))
#define GPU_IRQ_PEND(k) GREG(0x500 + 8 * (k))
#define GPU_HART_IRQ  GREG(0x600)
#define GPU_DMA_IRQ_EN   GREG(0x608)
#define GPU_DMA_IRQ_PEND GREG(0x610)
#define DMA_SRC(c)    GREG(0x1000 + 0x40 * (c) + 0x00)
#define DMA_DST(c)    GREG(0x1000 + 0x40 * (c) + 0x08)
#define DMA_COUNT(c)  GREG(0x1000 + 0x40 * (c) + 0x10)
#define DMA_GROUP(c)  GREG(0x1000 + 0x40 * (c) + 0x18)
#define DMA_PID(c)    GREG(0x1000 + 0x40 * (c) + 0x20)
#define DMA_RD(c)     GREG(0x1000 + 0x40 * (c) + 0x28)
#define DMA_RUN(c)    GREG(0x1000 + 0x40 * (c) + 0x30)
#define DMA_STRIDE(c) GREG(0x1000 + 0x40 * (c) + 0x38)
#define DMA_CTRL(c)   GREG(0x1800 + 8 * (c))
#define DMA_START_LOAD 1
#define DMA_START_BACK 3
// 32-bit word a of group g (nand_group.sv addresses)
#define GWIN(g, a)    ((volatile uint32_t*)(GPU_WIN + ((uint64_t)(g) << 30) + 4 * (uint64_t)(a)))
#define GROUP_REG(r)  ((1u << 24) | (r))
#define GROUP_PIDREG  GROUP_REG(0xFF00)
#define GROUP_GO      GROUP_REG(0xFF01)
