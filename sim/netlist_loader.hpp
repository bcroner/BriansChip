#pragma once

#include <cstdint>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace brians_arch {

struct NandInst {
    uint64_t pid = 1;
    uint64_t l_addr = 0;
    uint64_t r_addr = 0;
    uint64_t wb_addr = 0;
    uint64_t cond_branch_ip = 0;
};

// Imports standard .blif (Berkeley Logic Interchange Format) silicon netlists
// and lowers every gate directly into uniform 320-bit NAND instructions.
class NetlistLoader {
public:
    // const_bits, when given, points to two bit addresses holding constant 0 and
    // constant 1; they are needed only by gates whose output is a constant.
    template <typename AllocFn>
    static std::vector<NandInst> load_blif(const std::string& blif_text,
                                           uint64_t pid,
                                           AllocFn&& alloc_bit,
                                           std::unordered_map<std::string, uint64_t>& wire_map,
                                           const uint64_t* const_bits = nullptr) {
        std::vector<NandInst> prog;
        std::istringstream stream(blif_text);
        std::string line;

        auto get_or_alloc_wire = [&](const std::string& name) -> uint64_t {
            auto it = wire_map.find(name);
            if (it != wire_map.end()) return it->second;
            uint64_t addr = alloc_bit();
            wire_map[name] = addr;
            return addr;
        };

        auto emit_nand = [&](uint64_t l, uint64_t r, uint64_t wb) {
            prog.push_back(NandInst{pid, l, r, wb, 0});
            return wb;
        };

        auto emit_not = [&](uint64_t a) {
            return emit_nand(a, a, alloc_bit());
        };

        while (std::getline(stream, line)) {
            if (line.empty() || line[0] == '#') continue;
            std::istringstream ls(line);
            std::string directive;
            ls >> directive;

            if (directive == ".inputs" || directive == ".outputs") {
                std::string wire;
                while (ls >> wire) get_or_alloc_wire(wire);
            } else if (directive == ".names") {
                std::vector<std::string> ports;
                std::string p;
                while (ls >> p) ports.push_back(p);
                if (ports.empty()) continue;

                const std::string out_wire = ports.back();
                ports.pop_back();
                const uint64_t out_addr = get_or_alloc_wire(out_wire);

                // Read truth table rows (e.g., "11 1" for AND, "0 1" for NOT, "1- 1 / -1 1" for OR)
                std::vector<std::string> cubes;
                while (stream.peek() == '0' || stream.peek() == '1' || stream.peek() == '-') {
                    std::getline(stream, line);
                    std::istringstream rs(line);
                    std::string first, second;
                    rs >> first >> second;
                    // A gate with no inputs has rows of one field: its output value.
                    const std::string cube    = second.empty() ? std::string() : first;
                    const std::string out_val = second.empty() ? first : second;
                    if (out_val == "1") cubes.push_back(cube);
                }

                // Synthesize Sum-of-Products strictly out of 2-input NAND gates
                std::vector<uint64_t> product_terms;
                bool always_true = false;  // a row with no literals covers every input
                for (const auto& cube : cubes) {
                    std::vector<uint64_t> literals;
                    for (size_t i = 0; i < ports.size() && i < cube.size(); ++i) {
                        uint64_t w_addr = get_or_alloc_wire(ports[i]);
                        if (cube[i] == '1') literals.push_back(w_addr);
                        else if (cube[i] == '0') literals.push_back(emit_not(w_addr));
                    }
                    if (literals.empty()) { always_true = true; continue; }
                    uint64_t acc = literals[0];
                    for (size_t k = 1; k < literals.size(); ++k) {
                        uint64_t n = emit_nand(acc, literals[k], alloc_bit());
                        acc = emit_not(n); // AND = NOT(NAND)
                    }
                    product_terms.push_back(acc);
                }

                if (always_true || product_terms.empty()) {
                    // Constant output: 1 = NAND(0, 0), 0 = NAND(1, 1).
                    if (const_bits == nullptr) {
                        throw std::runtime_error("gate '" + out_wire +
                                                 "' is constant; pass const_bits to load_blif");
                    }
                    const uint64_t c = always_true ? const_bits[0] : const_bits[1];
                    emit_nand(c, c, out_addr);
                } else if (product_terms.size() == 1) {
                    // Copy single product term to out_addr via double-NAND
                    uint64_t inv = emit_not(product_terms[0]);
                    emit_nand(inv, inv, out_addr);
                } else if (product_terms.size() > 1) {
                    // OR all product terms via De Morgan NAND: OR(A,B) = NAND(NOT A, NOT B)
                    uint64_t acc = product_terms[0];
                    for (size_t k = 1; k < product_terms.size(); ++k) {
                        uint64_t na = emit_not(acc);
                        uint64_t nb = emit_not(product_terms[k]);
                        acc = (k + 1 == product_terms.size())
                            ? emit_nand(na, nb, out_addr)
                            : emit_nand(na, nb, alloc_bit());
                    }
                }
            }
        }
        return prog;
    }
};

} // namespace brians_arch
