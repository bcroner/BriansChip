// BriansChip BriansBonerCores 3SAT/2SAT, CDCL, & getfactors accelerator registers.
#pragma once
#include <stdint.h>

#define BONER_REGS              0x30002000UL
#define BREG(off)               ((volatile uint32_t*)(BONER_REGS + (off)))

// Core Control, Status, & 256-Var 2-SAT DMA Registers (0x00..0x7C)
#define BONER_CTRL              BREG(0x00)
#define BONER_STATUS            BREG(0x04)
#define BONER_SNOOP_LO          BREG(0x08)
#define BONER_CORE_R10(c)       BREG(0x10 + 4 * (c))      /* low word of core c's x10 */
#define BONER_CORE_R10_HI(c)    BREG(0x20 + 4 * (c))
#define BONER_CORE0_R10         BONER_CORE_R10(0)
#define BONER_MEM_ADDR          BREG(0x40)   /* bits 7:0 word, bit 8 dmem, bits 13:12 core */
#define BONER_MEM_DATA          BREG(0x44)   /* write: store a word, then the index advances */
#define BONER_RUN               BREG(0x48)   /* bits 3:0 run; read: bits 7:4 halted */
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
#define BONER_HBM_ASSIGN        BREG(0xA0)   /* write: var | 1<<16 true | 1<<17 false, or 1<<31 clear all; read: NCH */
#define BONER_HBM_PROBE         BREG(0xA4)   /* write: var; read: bit 0 true, bit 1 false */
#define BONER_HBM_NCH           BREG(0xA0)

// Hardware CDCL Decision-Stack & 4,096-Var Clause Engine (0x80..0x9C)
#define BONER_CDCL_CFG          BREG(0x80)
#define BONER_CDCL_BASE_ADDR    BREG(0x84)
#define BONER_CDCL_CTRL         BREG(0x88)
#define BONER_CDCL_STATUS       BREG(0x8C)
#define BONER_CDCL_DECISIONS    BREG(0x90)
#define BONER_CDCL_CONFLICTS    BREG(0x94)
#define BONER_CDCL_CLAUSE_IDX   BREG(0x98)
#define BONER_CDCL_CLAUSE_DATA  BREG(0x9C)

#define BONER_CDCL_FROM_HBM     (1U << 31)   /* in base_addr: clauses from HBM channel NCH-1, not the 64-line table */

#define BONER_CDCL_STAT_BUSY    0x1U
#define BONER_CDCL_STAT_SAT     0x2U
#define BONER_CDCL_STAT_UNSAT   0x4U
#define BONER_CDCL_STAT_ABORT   0x8U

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
    *BONER_CDCL_BASE_ADDR = base_addr & (BONER_CDCL_FROM_HBM | 0x0FFFFFFFU);
    *BONER_CDCL_CFG       = (uint32_t)(num_vars & 0xFFFU) | ((uint32_t)(num_beats & 0xFFFU) << 16);
    *BONER_CDCL_CTRL      = 1U;
    uint32_t st;
    do {
        st = *BONER_CDCL_STATUS;
    } while ((st & (BONER_CDCL_STAT_SAT | BONER_CDCL_STAT_UNSAT | BONER_CDCL_STAT_ABORT)) == 0U);
    return st;
}

/* Ends a search (finished or not); the registers can be changed on return. */
static inline void boner_cdcl_stop(void) {
    *BONER_CDCL_CTRL = 0U;
    while (*BONER_CDCL_STATUS & BONER_CDCL_STAT_BUSY) {}
}

/* ---- clause lines in HBM, for the streamer and the search engine ---- */

/* Address of line `line` of HBM channel NCH-1, the channel both read. */
static inline volatile uint32_t* boner_hbm_line(uint32_t line) {
    const uint64_t nch = *BONER_HBM_NCH;
    return (volatile uint32_t*)(0x80000000UL + (((uint64_t)line * nch + nch - 1U) << 6));
}

/* ---- the four accelerator cores ---- */

/* Load n words into core c's instruction memory (dmem = 0) or data memory (dmem = 1). */
static inline void boner_core_load(unsigned c, int dmem, const uint32_t* w, unsigned n) {
    *BONER_MEM_ADDR = (dmem ? 0x100U : 0U) | ((uint32_t)(c & 3U) << 12);
    for (unsigned i = 0; i < n; ++i) *BONER_MEM_DATA = w[i];
}

/* Instruction encodings for the cores' programs */
static inline uint32_t boner_addi(unsigned rd, unsigned rs1, int imm) {
    return ((uint32_t)(imm & 0xFFF) << 20) | (rs1 << 15) | (rd << 7) | 0x13U;
}
/* custom-0 (0x0B) instructions: funct3 2 = SAT3_V8 (8 clauses in vreg rs1 against
 * the assignment in xrs2 -> mask in xrd), 3 = VLOAD (vrd <- 8 dmem words at xrs1 + imm) */
static inline uint32_t boner_sat3_v8(unsigned rd, unsigned vrs1, unsigned rs2) {
    return (rs2 << 20) | (vrs1 << 15) | (2U << 12) | (rd << 7) | 0x0BU;
}
static inline uint32_t boner_vload(unsigned vrd, unsigned rs1, int imm) {
    return ((uint32_t)(imm & 0xFFF) << 20) | (rs1 << 15) | (3U << 12) | (vrd << 7) | 0x0BU;
}
#define BONER_ECALL 0x00000073U   /* halts the core */

/* A 3-literal clause for SAT3_V8 / SAT3_EVAL: literal i is true when a[var] != neg */
static inline uint32_t boner_pack_clause3(unsigned v0, int n0, unsigned v1, int n1, unsigned v2, int n2) {
    return (v0 & 63U) | (n0 ? 1U << 9 : 0U) | ((v1 & 63U) << 10) | (n1 ? 1U << 19 : 0U) |
           ((v2 & 63U) << 20) | (n2 ? 1U << 29 : 0U);
}
static inline int boner_eval_clause3(uint32_t c, uint64_t a) {
    return (int)((((a >> (c & 63U)) ^ (c >> 9)) | ((a >> ((c >> 10) & 63U)) ^ (c >> 19)) |
                  ((a >> ((c >> 20) & 63U)) ^ (c >> 29))) & 1U);
}
