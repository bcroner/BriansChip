// BriansChip BriansBonerCores 3SAT/2SAT & getfactors accelerator registers.
#pragma once
#include <stdint.h>

#define BONER_REGS        0x30002000UL
#define BREG(off)         ((volatile uint32_t*)(BONER_REGS + (off)))

#define BONER_CTRL        BREG(0x00)
#define BONER_STATUS      BREG(0x04)
#define BONER_SNOOP_LO    BREG(0x08)
#define BONER_CORE0_R10   BREG(0x10)
#define BONER_DMA_BASE    BREG(0x50)
#define BONER_DMA_CFG     BREG(0x54)
#define BONER_DMA_CTRL    BREG(0x58)
#define BONER_DMA_STATUS  BREG(0x5C)
#define BONER_DMA_IDX     BREG(0x60)
#define BONER_DMA_DATA    BREG(0x64)

static inline uint32_t boner_pack_2sat_edge(uint8_t src_v, int src_t, uint8_t dst_v, int dst_t) {
    return (uint32_t)src_v | (src_t ? 0x100U : 0U) | ((uint32_t)dst_v << 16) | (dst_t ? 0x1000000U : 0U);
}

static inline void boner_dma_stream_edges(const uint32_t* edges, uint16_t count, uint8_t dst_vreg, uint8_t core_mask) {
    *BONER_DMA_IDX = 0;
    for (uint16_t i = 0; i < count; ++i) *BONER_DMA_DATA = edges[i];
    *BONER_DMA_BASE = 0;
    *BONER_DMA_CFG  = (uint32_t)count | ((uint32_t)(dst_vreg & 0x1FU) << 16) | ((uint32_t)(core_mask & 0xFU) << 24);
    *BONER_DMA_CTRL = 1U;
    while ((*BONER_DMA_STATUS & 0x2U) == 0) {}
}

#define BONER_HBM_ADDR    BREG(0x70)
#define BONER_HBM_BEATS   BREG(0x74)
#define BONER_HBM_CTRL    BREG(0x78)
#define BONER_HBM_STATUS  BREG(0x7C)
