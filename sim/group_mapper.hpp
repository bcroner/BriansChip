#pragma once
// Group compiler: places a NAND program on a group of crossbar units
// (rtl/group/nand_group.sv), routes the signals that cross units through the
// group's Beneš network, and produces the configuration writes. Also a
// cycle-level model of the configured group, to check the RTL against.
//
// Placement: gates in dependency order; each goes to the unit that holds most
// of its operands and still has room, otherwise to the unit being filled
// (GATES per unit). Primary inputs (bits
// the program reads but never writes) become data bits, each in a unit that
// uses it. Every (signal, destination unit) pair that crosses units takes one
// output port of the source unit and one input port of the destination; all
// of them together form one permutation of the network's ports, routed with
// the looping algorithm. Inputs go first to the group's shared process bits,
// which every unit reads directly (no network port); after those are used,
// to data bits of the units. Inputs are configuration data, so a unit that reads
// an input kept elsewhere gets its own copy when it has a free data bit
// (most-read inputs first); only the rest cross the network.
#include "netlist_loader.hpp"

#include <algorithm>
#include <cstdint>
#include <functional>
#include <map>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace brians_arch::group {

struct Params {
    uint32_t units = 16, gates = 256, ports = 128, data = 32, shared = 512;
    uint32_t net_ports() const { return units * ports; }
    static uint32_t log2(uint32_t n) { uint32_t k = 0; while ((1u << k) < n) ++k; return k; }
    uint32_t net_cfg_bits() const { const uint32_t n = net_ports(); return n / 2 * (2 * log2(n) - 1); }
};

class MapError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

struct UnitCfg {
    std::vector<uint32_t> gate_word, port_word;
    std::vector<uint8_t> dval, dvld;
};

struct Mapping {
    Params prm;
    std::vector<UnitCfg> units;
    std::vector<uint8_t> sh_val, sh_vld;                                   // shared process bits
    std::unordered_map<uint64_t, uint32_t> shared_of;                      // input bit -> shared index
    std::vector<uint8_t> net_bits;                                         // switch settings, RTL order
    std::vector<uint32_t> perm;                                            // network input -> output
    std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>> gate_of;   // written bit -> (unit, gate)
    std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>> data_of;   // input bit -> (unit, data index)
    uint32_t cross_signals = 0, units_used = 0;
    std::vector<uint32_t> out_ports_used, in_ports_used;

    // (address, data) configuration writes, in the order to issue them
    std::vector<std::pair<uint32_t, uint32_t>> config_writes() const {
        std::vector<std::pair<uint32_t, uint32_t>> w;
        for (uint32_t u = 0; u < prm.units; ++u) {
            const uint32_t base = u << 16;
            for (uint32_t g = 0; g < prm.gates; ++g) w.push_back({base | g, units[u].gate_word[g]});
            for (uint32_t p = 0; p < prm.ports; ++p) w.push_back({base | (0x100 + p), units[u].port_word[p]});
            for (uint32_t k = 0; k * 32 < prm.data; ++k) {
                uint32_t v = 0, f = 0;
                for (uint32_t b = 0; b < 32 && k * 32 + b < prm.data; ++b) {
                    v |= uint32_t(units[u].dval[k * 32 + b]) << b;
                    f |= uint32_t(units[u].dvld[k * 32 + b]) << b;
                }
                w.push_back({base | (0x180 + k), v});
                w.push_back({base | (0x190 + k), f});
            }
        }
        for (uint32_t k = 0; k * 32 < prm.shared; ++k) {
            uint32_t v = 0, f = 0;
            for (uint32_t b = 0; b < 32 && k * 32 + b < prm.shared; ++b) {
                v |= uint32_t(sh_val[k * 32 + b]) << b;
                f |= uint32_t(sh_vld[k * 32 + b]) << b;
            }
            w.push_back({(1u << 24) | (0xE000 + k), v});
            w.push_back({(1u << 24) | (0xE100 + k), f});
        }
        for (uint32_t k = 0; k * 32 < net_bits.size(); ++k) {
            uint32_t v = 0;
            for (uint32_t b = 0; b < 32 && k * 32 + b < net_bits.size(); ++b) v |= uint32_t(net_bits[k * 32 + b]) << b;
            w.push_back({(1u << 24) | k, v});
        }
        return w;
    }
};

// ---------------------------------------------------------------- Beneš routing
// perm: input -> output, a full permutation of n = 2^k ports. Appends the
// switch settings in the RTL's order: input column, upper, lower, output column.
inline void benes_route(const std::vector<uint32_t>& perm, std::vector<uint8_t>& bits) {
    const uint32_t n = uint32_t(perm.size());
    if (n == 2) { bits.push_back(perm[0] == 1 ? 1 : 0); return; }
    std::vector<uint32_t> inv(n);
    for (uint32_t i = 0; i < n; ++i) inv[perm[i]] = i;
    std::vector<int> color(n, -1);   // 0: upper network, 1: lower
    for (uint32_t s = 0; s < n; s += 2) {
        if (color[s] != -1) continue;
        uint32_t x = s;
        int c = 0;
        while (color[x] == -1) {
            color[x] = c;
            const uint32_t y = inv[perm[x] ^ 1u];   // feeds the partner output: other network
            if (color[y] == -1) color[y] = 1 - c;
            x = y ^ 1u;                              // partner input of y: same network as x
        }
    }
    const uint32_t h = n / 2;
    std::vector<uint32_t> up(h), lo(h);
    for (uint32_t i = 0; i < n; ++i) (color[i] == 0 ? up : lo)[i >> 1] = perm[i] >> 1;
    for (uint32_t s = 0; s < h; ++s) bits.push_back(color[2 * s] == 0 ? 0 : 1);
    benes_route(up, bits);
    benes_route(lo, bits);
    for (uint32_t j = 0; j < h; ++j) bits.push_back(color[inv[2 * j]] == 0 ? 0 : 1);
}

// Where a full permutation ends up after the switches (to check the routing).
inline std::vector<uint32_t> benes_apply(const std::vector<uint8_t>& bits, size_t& at, uint32_t n) {
    // returns dest[i] = output reached by input i
    if (n == 2) { const uint8_t c = bits[at++]; return c ? std::vector<uint32_t>{1, 0} : std::vector<uint32_t>{0, 1}; }
    const uint32_t h = n / 2;
    std::vector<uint8_t> in_c(bits.begin() + long(at), bits.begin() + long(at + h));
    at += h;
    const auto up = benes_apply(bits, at, h), lo = benes_apply(bits, at, h);
    std::vector<uint8_t> out_c(bits.begin() + long(at), bits.begin() + long(at + h));
    at += h;
    std::vector<uint32_t> dest(n);
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t s = i >> 1;
        const bool top = (i & 1) == (in_c[s] ? 1u : 0u);   // straight: even input -> top (upper)
        const uint32_t o = top ? up[s] : lo[s];              // output index j of the subnetwork
        const bool from_upper = top;
        // output switch j: straight: top (upper) -> 2j, bottom (lower) -> 2j+1
        dest[i] = 2 * o + ((from_upper ? 0u : 1u) ^ (out_c[o] ? 1u : 0u));
    }
    return dest;
}

// ---------------------------------------------------------------- mapping
inline Mapping map_program(const std::vector<NandInst>& prog, const std::function<uint8_t(uint64_t)>& input_value,
                           Params prm = {}, uint32_t cap = 0 /* gates per unit; 0: spread evenly over the group */) {
    Mapping m;
    m.prm = prm;
    const uint32_t P = prm.ports, G = prm.gates, D = prm.data, U = prm.units;
    if (P == 0 || U == 0 || (prm.net_ports() & (prm.net_ports() - 1)) || prm.net_ports() < 2)
        throw MapError("units x ports must be a power of 2, at least 2");
    if (G + P + D + 2 + prm.shared > 1024 || prm.shared > 8192 || G + D > 1024 || G > 256 || P > 128 || D > 512)   // RTL address map: gates 0x000-0x0FF, ports 0x100-0x17F
        throw MapError("unit too large for the configuration layout");
    const size_t n = prog.size();
    const uint32_t SH = prm.shared;
    m.sh_val.assign(SH, 0);
    m.sh_vld.assign(SH, 0);
    std::unordered_map<uint64_t, uint32_t> writer;
    for (uint32_t i = 0; i < n; ++i)
        if (!writer.emplace(prog[i].wb_addr, i).second) throw MapError("bit written twice: " + std::to_string(prog[i].wb_addr));
    // dependency order (Kahn, program order breaks ties)
    std::vector<uint32_t> indeg(n, 0);
    std::vector<std::vector<uint32_t>> users(n);
    for (uint32_t i = 0; i < n; ++i)
        for (uint64_t a : {prog[i].l_addr, prog[i].r_addr}) {
            auto it = writer.find(a);
            if (it == writer.end()) continue;
            if (it->second == i) throw MapError("instruction reads its own result");
            ++indeg[i];
            users[it->second].push_back(i);
        }
    std::vector<uint32_t> order, ready;
    for (uint32_t i = 0; i < n; ++i) if (!indeg[i]) ready.push_back(i);
    std::sort(ready.begin(), ready.end(), std::greater<>());
    while (!ready.empty()) {
        const uint32_t i = ready.back();
        ready.pop_back();
        order.push_back(i);
        for (uint32_t j : users[i]) if (--indeg[j] == 0) { ready.push_back(j); std::sort(ready.begin(), ready.end(), std::greater<>()); }
    }
    if (order.size() != n) throw MapError("the program has a dependency cycle");
    {   // the most-read inputs go to the shared process bits
        std::map<uint64_t, uint32_t> reads;
        for (uint32_t i = 0; i < n; ++i) {
            if (!writer.count(prog[i].l_addr)) ++reads[prog[i].l_addr];
            if (prog[i].r_addr != prog[i].l_addr && !writer.count(prog[i].r_addr)) ++reads[prog[i].r_addr];
        }
        std::vector<std::pair<uint32_t, uint64_t>> v;
        for (auto& [a, c] : reads) v.push_back({c, a});
        std::stable_sort(v.begin(), v.end(), [](auto& x, auto& y) { return x.first > y.first; });
        for (size_t k = 0; k < v.size() && k < SH; ++k) {
            m.shared_of[v[k].second] = uint32_t(k);
            m.sh_val[k] = input_value(v[k].second) & 1;
            m.sh_vld[k] = 1;
        }
    }
    if (n > size_t(U) * G) throw MapError("program needs " + std::to_string((n + G - 1) / G) + " units, the group has " + std::to_string(U));
    // Placement, inputs included: a gate goes to the unit holding most of its
    // operands (gates or inputs already placed) that has room for it and for its
    // inputs not placed yet; otherwise to the unit being filled. An input is
    // placed with the first gate that reads it.
    std::vector<uint32_t> unit_of(n), slot_of(n), fill(U, 0), dused(U, 0);
    m.units.assign(U, UnitCfg{std::vector<uint32_t>(G, 0), std::vector<uint32_t>(P, 0), std::vector<uint8_t>(D, 0), std::vector<uint8_t>(D, 0)});
    uint32_t cur = 0;
    if (cap == 0) cap = std::min<uint32_t>(G, uint32_t((n + U - 1) / U));
    cap = std::max<uint32_t>(1, std::min(cap, G));
    for (uint32_t k = 0; k < n; ++k) {
        const uint32_t i = order[k];
        const uint64_t ops[2] = {prog[i].l_addr, prog[i].r_addr};
        uint32_t need_data = 0;   // inputs of this gate not placed yet
        for (int q = 0; q < 2; ++q)
            if (!writer.count(ops[q]) && !m.shared_of.count(ops[q]) && !m.data_of.count(ops[q]) && !(q == 1 && ops[1] == ops[0])) ++need_data;
        auto unit_of_op = [&](uint64_t a) -> int {
            auto w = writer.find(a);
            if (w != writer.end()) return int(unit_of[w->second]);
            auto d = m.data_of.find(a);
            return d == m.data_of.end() ? -1 : int(d->second.first);
        };
        auto fits = [&](uint32_t u) { return fill[u] < cap && dused[u] + need_data <= D; };
        int best = -1, bs = 0;
        for (uint64_t a : ops) {
            const int u = unit_of_op(a);
            if (u < 0 || !fits(uint32_t(u))) continue;
            int sc = (unit_of_op(ops[0]) == u) + (unit_of_op(ops[1]) == u);
            if (sc > bs) { bs = sc; best = u; }
        }
        if (best < 0) {
            uint32_t c = cur;
            while (c < U && !fits(c)) ++c;
            if (c == U) for (c = 0; c < U && !fits(c); ++c) {}
            if (c == U) throw MapError("program does not fit: " + std::to_string(n) + " gates, " + std::to_string(U) + " units");
            best = int(c);
            if (fill[c] < cap) cur = c;
        }
        const uint32_t u = uint32_t(best);
        unit_of[i] = u;
        slot_of[i] = fill[u]++;
        for (int q = 0; q < 2; ++q) {
            const uint64_t a = ops[q];
            if (writer.count(a) || m.shared_of.count(a) || m.data_of.count(a)) continue;
            const uint32_t d = dused[u]++;
            m.data_of[a] = {u, d};
            m.units[u].dval[d] = input_value(a) & 1;
            m.units[u].dvld[d] = 1;
        }
    }
    m.units_used = 0;
    for (uint32_t u = 0; u < U; ++u) if (fill[u]) ++m.units_used;
    for (uint32_t i = 0; i < n; ++i) m.gate_of[prog[i].wb_addr] = {unit_of[i], slot_of[i]};
    // copies of inputs in the units that read them, as data bits allow
    std::map<std::pair<uint64_t, uint32_t>, uint32_t> copy_of;   // (input, unit) -> data index
    {
        std::map<std::pair<uint64_t, uint32_t>, uint32_t> reads;   // (input, unit) -> gates reading it there
        for (uint32_t i = 0; i < n; ++i)
            for (int q = 0; q < 2; ++q) {
                const uint64_t a = q ? prog[i].r_addr : prog[i].l_addr;
                if (q == 1 && prog[i].r_addr == prog[i].l_addr) break;
                auto d = m.data_of.find(a);
                if (d != m.data_of.end() && d->second.first != unit_of[i]) ++reads[{a, unit_of[i]}];
            }
        std::vector<std::pair<uint32_t, std::pair<uint64_t, uint32_t>>> want;
        for (auto& [k, c] : reads) want.push_back({c, k});
        std::stable_sort(want.begin(), want.end(), [](auto& x, auto& y) { return x.first > y.first; });
        for (auto& [c, k] : want) {
            const uint32_t u = k.second;
            if (dused[u] >= D) continue;
            const uint32_t d = dused[u]++;
            m.units[u].dval[d] = input_value(k.first) & 1;
            m.units[u].dvld[d] = 1;
            copy_of[k] = d;
        }
    }
    // operand selectors and network ports
    m.out_ports_used.assign(U, 0);
    m.in_ports_used.assign(U, 0);
    std::map<std::pair<uint64_t, uint32_t>, uint32_t> in_port;   // (signal, destination unit) -> port
    m.perm.assign(prm.net_ports(), UINT32_MAX);
    auto source_of = [&](uint64_t a) -> std::pair<uint32_t, uint32_t> {   // (unit, local index in "gate or data" space)
        auto w = writer.find(a);
        if (w != writer.end()) return {unit_of[w->second], slot_of[w->second]};
        const auto d = m.data_of.at(a);
        return {d.first, G + d.second};
    };
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t u = unit_of[i];
        uint32_t sel[2];
        const uint64_t ops[2] = {prog[i].l_addr, prog[i].r_addr};
        for (int k = 0; k < 2; ++k) {
            auto sh = m.shared_of.find(ops[k]);
            if (sh != m.shared_of.end()) { sel[k] = G + P + D + 2 + sh->second; continue; }
            auto cp = copy_of.find({ops[k], u});
            if (cp != copy_of.end()) { sel[k] = G + P + cp->second; continue; }
            const auto [su, sl] = source_of(ops[k]);
            if (su == u) { sel[k] = sl < G ? sl : G + P + (sl - G); continue; }
            auto key = std::make_pair(ops[k], u);
            auto f = in_port.find(key);
            if (f == in_port.end()) {
                if (m.out_ports_used[su] >= P) throw MapError("unit " + std::to_string(su) + " needs more than " + std::to_string(P) + " output ports");
                if (m.in_ports_used[u] >= P) throw MapError("unit " + std::to_string(u) + " needs more than " + std::to_string(P) + " input ports");
                const uint32_t op = m.out_ports_used[su]++, ip = m.in_ports_used[u]++;
                m.units[su].port_word[op] = sl | (1u << 31);
                m.perm[su * P + op] = u * P + ip;
                f = in_port.emplace(key, ip).first;
                ++m.cross_signals;
            }
            sel[k] = G + f->second;
        }
        m.units[u].gate_word[slot_of[i]] = sel[0] | (sel[1] << 16) | (1u << 31);
    }
    // complete the permutation with the unused ports and route it
    std::vector<uint8_t> taken(prm.net_ports(), 0);
    for (uint32_t x : m.perm) if (x != UINT32_MAX) taken[x] = 1;
    uint32_t free_out = 0;
    for (auto& x : m.perm)
        if (x == UINT32_MAX) { while (taken[free_out]) ++free_out; x = free_out; taken[free_out] = 1; }
    benes_route(m.perm, m.net_bits);
    size_t at = 0;
    if (benes_apply(m.net_bits, at, prm.net_ports()) != m.perm) throw MapError("internal: network routing check failed");
    return m;
}

// ---------------------------------------------------------------- cycle model
// Same rules as the RTL: each cycle, every configured gate whose operands are
// valid and that has not fired yet fires, from the state at the start of the
// cycle. Returns the cycles until every configured gate has fired.
struct ModelResult { std::vector<std::vector<uint8_t>> gval; uint32_t cycles = 0; };

inline ModelResult run_model(const Mapping& m, uint32_t max_cycles = 1u << 20) {
    const Params& p = m.prm;
    const uint32_t G = p.gates, P = p.ports, D = p.data, U = p.units;
    ModelResult r;
    r.gval.assign(U, std::vector<uint8_t>(G, 0));
    std::vector<std::vector<uint8_t>> fired(U, std::vector<uint8_t>(G, 0));
    auto all_done = [&] {
        for (uint32_t u = 0; u < U; ++u)
            for (uint32_t g = 0; g < G; ++g) if ((m.units[u].gate_word[g] >> 31) && !fired[u][g]) return false;
        return true;
    };
    std::vector<uint8_t> nval(p.net_ports()), nvld(p.net_ports());
    while (!all_done()) {
        if (r.cycles >= max_cycles) throw MapError("the configured group never finishes");
        // network: output ports -> input ports
        std::vector<uint8_t> ival(p.net_ports(), 0), ivld(p.net_ports(), 0);
        for (uint32_t u = 0; u < U; ++u)
            for (uint32_t q = 0; q < P; ++q) {
                const uint32_t w = m.units[u].port_word[q];
                uint8_t v = 0, f = 0;
                if (w >> 31) {
                    const uint32_t s = w & 1023;
                    if (s < G) { v = r.gval[u][s]; f = fired[u][s]; }
                    else if (s - G < D) { v = m.units[u].dval[s - G]; f = m.units[u].dvld[s - G]; }
                }
                ival[m.perm[u * P + q]] = v;
                ivld[m.perm[u * P + q]] = f;
            }
        auto nv = r.gval;
        auto nf = fired;
        bool any = false;
        for (uint32_t u = 0; u < U; ++u)
            for (uint32_t g = 0; g < G; ++g) {
                const uint32_t w = m.units[u].gate_word[g];
                if (!(w >> 31) || fired[u][g]) continue;
                auto src = [&](uint32_t s, uint8_t& v, uint8_t& f) {
                    if (s < G) { v = r.gval[u][s]; f = fired[u][s]; }
                    else if (s < G + P) { v = ival[u * P + (s - G)]; f = ivld[u * P + (s - G)]; }
                    else if (s < G + P + D) { v = m.units[u].dval[s - G - P]; f = m.units[u].dvld[s - G - P]; }
                    else if (s == G + P + D) { v = 0; f = 1; }
                    else if (s == G + P + D + 1) { v = 1; f = 1; }
                    else if (s - (G + P + D + 2) < p.shared) { v = m.sh_val[s - (G + P + D + 2)]; f = m.sh_vld[s - (G + P + D + 2)]; }
                    else { v = 0; f = 0; }
                };
                uint8_t a, fa, b, fb;
                src(w & 1023, a, fa);
                src((w >> 16) & 1023, b, fb);
                if (fa && fb) { nv[u][g] = uint8_t(!(a & b)); nf[u][g] = 1; any = true; }
            }
        r.gval.swap(nv);
        fired.swap(nf);
        ++r.cycles;
        if (!any) throw MapError("the configured group stalls (an operand never becomes valid)");
    }
    (void)nval; (void)nvld;
    return r;
}

}  // namespace brians_arch::group
