// BriansChip BriansBonerCores 3SAT/2SAT, CDCL, & getfactors accelerator registers.
#pragma once
#include <stdint.h>

#define BONER_REGS              0x30002000UL
#define BREG(off)               ((volatile uint32_t*)(BONER_REGS + (off)))

// Core Control, Status, & 256-Var 2-SAT DMA Registers (0x00..0x7C)
#define BONER_CTRL              BREG(0x00)
#define BONER_STATUS            BREG(0x04)
#define BONER_SNOOP_LO          BREG(0x08)
#define BONER_CORE0_R10         BREG(0x10)
#define BONER_DMA_BASE          BREG(0x50)
#define BONER_DMA_CFG           BREG(0x54)
#define BONER_DMA_CTRL          BREG(0x58)
#define BONER_DMA_STATUS        BREG(0x5C)
#define BONER_DMA_IDX           BREG(0x60)
#define BONER_DMA_DATA          BREG(0x64)

#define BONER_HBM_ADDR          BREG(0x70)
#define BONER_HBM_BEATS         BREG(0x74)
#define BONER_HBM_CTRL          BREG(0x78)
#define BONER_HBM_STATUS        BREG(0x7C)

// Hardware CDCL Decision-Stack & 4,096-Var Clause Engine (0x80..0x9C)
#define BONER_CDCL_CFG          BREG(0x80)
#define BONER_CDCL_BASE_ADDR    BREG(0x84)
#define BONER_CDCL_CTRL         BREG(0x88)
#define BONER_CDCL_STATUS       BREG(0x8C)
#define BONER_CDCL_DECISIONS    BREG(0x90)
#define BONER_CDCL_CONFLICTS    BREG(0x94)
#define BONER_CDCL_CLAUSE_IDX   BREG(0x98)
#define BONER_CDCL_CLAUSE_DATA  BREG(0x9C)

#define BONER_CDCL_STAT_BUSY    0x1U
#define BONER_CDCL_STAT_SAT     0x2U
#define BONER_CDCL_STAT_UNSAT   0x4U

static inline uint32_t boner_pack_2sat_edge(uint8_t src_v, int src_t, uint8_t dst_v, int dst_t) {
    return (uint32_t)src_v | (src_t ? 0x100U : 0U) | ((uint32_t)dst_v << 16) | (dst_t ? 0x1000000U : 0U);
}

static inline uint32_t boner_pack_edge12(uint16_t src_v, int src_t, uint16_t dst_v, int dst_t) {
    return (uint32_t)(src_v & 0xFFFU) | (src_t ? (1U << 12) : 0U) |
           ((uint32_t)(dst_v & 0xFFFU) << 16) | (dst_t ? (1U << 28) : 0U);
}

static inline void boner_dma_stream_edges(const uint32_t* edges, uint16_t count, uint8_t dst_vreg, uint8_t core_mask) {
    *BONER_DMA_IDX = 0;
    for (uint16_t i = 0; i < count; ++i) *BONER_DMA_DATA = edges[i];
    *BONER_DMA_BASE = 0;
    *BONER_DMA_CFG  = (uint32_t)count | ((uint32_t)(dst_vreg & 0x1FU) << 16) | ((uint32_t)(core_mask & 0xFU) << 24);
    *BONER_DMA_CTRL = 1U;
    while ((*BONER_DMA_STATUS & 0x2U) == 0) {}
}

static inline void boner_cdcl_upload_edges(uint16_t word_offset, const uint32_t* edges, uint16_t count) {
    *BONER_CDCL_CLAUSE_IDX = (uint32_t)(word_offset & 0xFFFU);
    for (uint16_t i = 0; i < count; ++i) {
        *BONER_CDCL_CLAUSE_DATA = edges[i];
    }
}

static inline uint32_t boner_cdcl_solve(uint16_t num_vars, uint16_t num_beats, uint32_t base_addr) {
    *BONER_CDCL_BASE_ADDR = base_addr & 0x0FFFFFFFU;
    *BONER_CDCL_CFG       = (uint32_t)(num_vars & 0xFFFU) | ((uint32_t)(num_beats & 0xFFFU) << 16);
    *BONER_CDCL_CTRL      = 1U;
    uint32_t st;
    do {
        st = *BONER_CDCL_STATUS;
    } while ((st & (BONER_CDCL_STAT_SAT | BONER_CDCL_STAT_UNSAT)) == 0U);
    return st;
}

static inline void boner_cdcl_stop(void) {
    *BONER_CDCL_CTRL = 0U;
}
