#pragma once

#include "netlist_loader.hpp"
#include <algorithm>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace brians_arch {

struct MemoryBlock16 {
    uint16_t data = 0;
    uint16_t clean = 0xFFFF;
    uint16_t read_ack = 0xFFFF;
};

// Bit-addressed process memory in 16-bit blocks, each bit with a CLEAN flag
// (written and valid to read) and a READ_ACK flag (consumed by its readers).
class ProcessBitMemory {
public:
    uint64_t alloc_stack_bits(uint64_t count) {
        uint64_t base = stack_ptr_;
        stack_ptr_ += count;
        return base;
    }

    void write_bit(uint64_t addr, uint8_t val) {
        const uint64_t blk_id = addr >> 4;
        const uint8_t bit_off = static_cast<uint8_t>(addr & 15ULL);
        auto& blk = blocks_[blk_id];
        if (val & 1U) blk.data = static_cast<uint16_t>(blk.data | (1U << bit_off));
        else          blk.data = static_cast<uint16_t>(blk.data & ~(1U << bit_off));
        blk.clean = static_cast<uint16_t>(blk.clean | (1U << bit_off));
    }

    uint8_t read_bit(uint64_t addr) const {
        const uint64_t blk_id = addr >> 4;
        const uint8_t bit_off = static_cast<uint8_t>(addr & 15ULL);
        auto it = blocks_.find(blk_id);
        return (it == blocks_.end()) ? 0 : static_cast<uint8_t>((it->second.data >> bit_off) & 1U);
    }

    void mark_dirty(uint64_t addr) {
        const uint64_t blk_id = addr >> 4;
        const uint8_t bit_off = static_cast<uint8_t>(addr & 15ULL);
        auto& blk = blocks_[blk_id];
        blk.clean = static_cast<uint16_t>(blk.clean & ~(1U << bit_off));
        blk.read_ack = static_cast<uint16_t>(blk.read_ack & ~(1U << bit_off));
    }

    bool is_clean(uint64_t addr) const {
        const uint64_t blk_id = addr >> 4;
        const uint8_t bit_off = static_cast<uint8_t>(addr & 15ULL);
        auto it = blocks_.find(blk_id);
        return (it == blocks_.end()) ? true : (((it->second.clean >> bit_off) & 1U) != 0);
    }

    void mark_read_ack(uint64_t addr) {
        const uint64_t blk_id = addr >> 4;
        const uint8_t bit_off = static_cast<uint8_t>(addr & 15ULL);
        auto& blk = blocks_[blk_id];
        blk.read_ack = static_cast<uint16_t>(blk.read_ack | (1U << bit_off));
    }

private:
    uint64_t stack_ptr_ = 0;
    std::unordered_map<uint64_t, MemoryBlock16> blocks_;
};

struct SimStats {
    uint64_t cycles = 0;
    uint64_t total_nands_executed = 0;
    uint64_t max_parallel_nands = 0;
};

// A program that cannot run: a bit written twice, or a dependency cycle.
class ProgramError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

// Dataflow execution of a NAND program. Every write-back bit is marked DIRTY
// first; an instruction fires once both operand bits are CLEAN, writes its
// result (marking it CLEAN) and acknowledges its operands. Instructions fire in
// waves, at most max_parallel per cycle (65,536 = one 16x16 tile of 256-NAND units).
//
// Programs are single-assignment: each bit is written by at most one
// instruction. A bit no instruction writes keeps its initial (CLEAN) value.
inline SimStats execute_turing_program(ProcessBitMemory& mem, const std::vector<NandInst>& prog,
                                       size_t max_parallel = 65536) {
    SimStats stats{};
    const size_t n = prog.size();
    if (n == 0) return stats;
    if (max_parallel == 0) throw ProgramError("max_parallel must be at least 1");

    std::unordered_map<uint64_t, size_t> writer;
    writer.reserve(n * 2);
    for (size_t i = 0; i < n; ++i) {
        if (!writer.emplace(prog[i].wb_addr, i).second) {
            throw ProgramError("bit " + std::to_string(prog[i].wb_addr) +
                               " is written by more than one instruction");
        }
    }

    // Dependency graph: instruction i waits for the writers of its operands.
    std::vector<uint32_t> pending(n, 0);
    std::vector<std::vector<size_t>> consumers(n);
    for (size_t i = 0; i < n; ++i) {
        const uint64_t ops[2] = {prog[i].l_addr, prog[i].r_addr};
        for (int k = 0; k < 2; ++k) {
            if (k == 1 && ops[1] == ops[0]) break;  // NOT gate: same operand twice
            auto it = writer.find(ops[k]);
            if (it == writer.end()) continue;
            if (it->second == i) {
                throw ProgramError("instruction " + std::to_string(i) + " reads its own result");
            }
            ++pending[i];
            consumers[it->second].push_back(i);
        }
    }

    for (const auto& inst : prog) mem.mark_dirty(inst.wb_addr);

    std::vector<size_t> ready, next;
    for (size_t i = 0; i < n; ++i) if (pending[i] == 0) ready.push_back(i);

    size_t completed = 0;
    while (completed < n) {
        if (ready.empty()) throw ProgramError("dependency cycle: no instruction can fire");
        const size_t wave = std::min(ready.size(), max_parallel);
        stats.cycles++;
        stats.total_nands_executed += wave;
        stats.max_parallel_nands = std::max<uint64_t>(stats.max_parallel_nands, wave);

        next.assign(ready.begin() + static_cast<std::ptrdiff_t>(wave), ready.end());
        for (size_t w = 0; w < wave; ++w) {
            const auto& inst = prog[ready[w]];
            const uint8_t out = static_cast<uint8_t>((~(mem.read_bit(inst.l_addr) & mem.read_bit(inst.r_addr))) & 1U);
            mem.mark_read_ack(inst.l_addr);
            mem.mark_read_ack(inst.r_addr);
            mem.write_bit(inst.wb_addr, out);
            ++completed;
        }
        // Results become visible to consumers in the next cycle.
        for (size_t w = 0; w < wave; ++w) {
            for (size_t c : consumers[ready[w]]) {
                if (--pending[c] == 0) next.push_back(c);
            }
        }
        ready.swap(next);
    }
    return stats;
}

} // namespace brians_arch
