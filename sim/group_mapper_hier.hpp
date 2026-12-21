#pragma once
// Group compiler and cycle model for groups of hierarchical units
// (rtl/group/nand_unit_hier.sv, nand_group.sv with HIER = 1).
//
// Each gate reads its operands from its cluster's 16-entry window: the
// cluster's own gates, or import registers fed through the unit switch
// (+1 cycle) from other clusters' exports, data bits, shared-bit ports, or
// network inputs (+2 cycles from another unit). The compiler assigns gates to
// units as the crossbar-unit compiler does (sim/group_mapper.hpp: spread
// evenly, next to their operands, which keeps the network routable), then
// inside each unit orders the gates so each output's cone stays together,
// packs the 16 clusters under the window, import and export limits (a gate
// that fits no cluster of its unit spills to the units holding its operands,
// then to the nearest units with room),
// allocates the unit ports and routes the group
// network (sim/group_mapper.hpp's Beneš router). When the unit holding a
// value has no network output left, a unit that already receives the value
// passes it on (its switch can route a network input to a network output):
// two more cycles per hop, and the dataflow rule waits for them.
#include "group_mapper.hpp"

#include <algorithm>
#include <cstdint>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>

namespace brians_arch::group_hier {

using group::MapError;

struct Params {
    uint32_t units = 16;
    uint32_t C = 16, K = 16, W = 16, I = 8, E = 12, S = 32, D = 32, P = 128, SH = 512;
    uint32_t gates() const { return C * K; }
    uint32_t net_ports() const { return units * P; }
    uint32_t NI() const { return C * I; }
    uint32_t NE() const { return C * E; }
    uint32_t XO() const { return C * I + P; }
};

struct UnitCfg {
    std::vector<uint32_t> gate, win, exs, shs, xs;   // configuration words
    std::vector<uint8_t> dval, dvld;
};

struct Mapping {
    Params prm;
    std::vector<UnitCfg> units;
    std::vector<uint8_t> sh_val, sh_vld, net_bits;
    std::vector<uint32_t> perm;
    std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>> gate_of;   // written bit -> (unit, gate)
    uint32_t clusters_used = 0, units_used = 0;
    uint32_t local_reads = 0, cluster_reads = 0, unit_reads = 0, input_reads = 0;   // operand reads by level
    uint32_t max_netin = 0, max_netout = 0, spilled = 0;   // spilled: gates placed outside the unit first chosen
    uint32_t duplicated = 0;   // gates computed a second time because their cluster had no export left

    std::vector<std::pair<uint32_t, uint32_t>> config_writes() const {
        std::vector<std::pair<uint32_t, uint32_t>> w;
        for (uint32_t u = 0; u < prm.units; ++u) {
            const uint32_t b = u << 16;
            const auto& c = units[u];
            for (uint32_t i = 0; i < c.gate.size(); ++i) w.push_back({b | i, c.gate[i]});
            for (uint32_t i = 0; i < c.win.size(); ++i) w.push_back({b | (0x100 + i), c.win[i]});
            for (uint32_t i = 0; i < c.exs.size(); ++i) w.push_back({b | (0x200 + i), c.exs[i]});
            for (uint32_t i = 0; i < c.xs.size(); ++i) w.push_back({b | (0x300 + i), c.xs[i]});
            for (uint32_t i = 0; i < c.shs.size(); ++i) w.push_back({b | (0x400 + i), c.shs[i]});
            for (uint32_t k = 0; k * 32 < prm.D; ++k) {
                uint32_t v = 0, f = 0;
                for (uint32_t bit = 0; bit < 32 && k * 32 + bit < prm.D; ++bit) {
                    v |= uint32_t(c.dval[k * 32 + bit]) << bit;
                    f |= uint32_t(c.dvld[k * 32 + bit]) << bit;
                }
                w.push_back({b | (0x440 + k), v});
                w.push_back({b | (0x450 + k), f});
            }
        }
        for (uint32_t k = 0; k * 32 < prm.SH; ++k) {
            uint32_t v = 0, f = 0;
            for (uint32_t bit = 0; bit < 32 && k * 32 + bit < prm.SH; ++bit) {
                v |= uint32_t(sh_val[k * 32 + bit]) << bit;
                f |= uint32_t(sh_vld[k * 32 + bit]) << bit;
            }
            w.push_back({(1u << 24) | (0xE000 + k), v});
            w.push_back({(1u << 24) | (0xE100 + k), f});
        }
        for (uint32_t k = 0; k * 32 < net_bits.size(); ++k) {
            uint32_t v = 0;
            for (uint32_t bit = 0; bit < 32 && k * 32 + bit < net_bits.size(); ++bit) v |= uint32_t(net_bits[k * 32 + bit]) << bit;
            w.push_back({(1u << 24) | k, v});
        }
        return w;
    }
};

inline Mapping map_program(const std::vector<NandInst>& prog_in, const std::function<uint8_t(uint64_t)>& input_value,
                           Params prm = {}, uint32_t unit_cap = 0 /* gates per unit; 0: spread evenly */) {
    std::vector<NandInst> prog = prog_in;   // duplicated gates are appended (see below)
    const uint32_t U = prm.units, C = prm.C, K = prm.K, I = prm.I, E = prm.E, S = prm.S, D = prm.D, P = prm.P, SH = prm.SH;
    if (prm.W != 16 || K > 16 || I + 16 > 32 || prm.NE() + D + S + P + 2 > 512 || SH > 1024 || C * 16 > 256 ||
        prm.NE() > 256 || prm.XO() > 256 || S > 64 || D > 512 || E > K)
        throw MapError("parameters outside the RTL's configuration layout");
    if ((prm.net_ports() & (prm.net_ports() - 1)) || prm.net_ports() < 2) throw MapError("units x ports must be a power of 2");
    const size_t n = prog.size();
    Mapping m;
    m.prm = prm;

    std::unordered_map<uint64_t, uint32_t> writer;
    for (uint32_t i = 0; i < n; ++i)
        if (!writer.emplace(prog[i].wb_addr, i).second) throw MapError("bit written twice: " + std::to_string(prog[i].wb_addr));
    std::vector<std::vector<uint32_t>> users(n);
    for (uint32_t i = 0; i < n; ++i)
        for (uint64_t a : {prog[i].l_addr, prog[i].r_addr}) {
            auto w = writer.find(a);
            if (w == writer.end()) continue;
            if (w->second == i) throw MapError("instruction reads its own result");
            users[w->second].push_back(i);
        }
    // order: depth-first from each output (a gate nobody reads), operands first
    std::vector<uint32_t> order;
    {
        std::vector<uint8_t> state(n, 0);   // 0 new, 1 on stack, 2 done
        for (uint32_t root = 0; root < n; ++root) {
            if (!users[root].empty() || state[root]) continue;
            std::vector<std::pair<uint32_t, int>> st{{root, 0}};
            state[root] = 1;
            while (!st.empty()) {
                auto& [g, k] = st.back();
                if (k < 2) {
                    const uint64_t a = k == 0 ? prog[g].l_addr : prog[g].r_addr;
                    ++k;
                    auto w = writer.find(a);
                    if (w == writer.end()) continue;
                    if (state[w->second] == 1) throw MapError("the program has a dependency cycle");
                    if (state[w->second] == 0) { state[w->second] = 1; st.push_back({w->second, 0}); }
                    continue;
                }
                state[g] = 2;
                order.push_back(g);
                st.pop_back();
            }
        }
        if (order.size() != n) throw MapError("the program has a dependency cycle");
    }
    // shared process bits: the most-read inputs
    m.sh_val.assign(SH, 0);
    m.sh_vld.assign(SH, 0);
    std::unordered_map<uint64_t, uint32_t> shared_of;
    {
        std::map<uint64_t, uint32_t> reads;
        for (uint32_t i = 0; i < n; ++i) {
            if (!writer.count(prog[i].l_addr)) ++reads[prog[i].l_addr];
            if (prog[i].r_addr != prog[i].l_addr && !writer.count(prog[i].r_addr)) ++reads[prog[i].r_addr];
        }
        std::vector<std::pair<uint32_t, uint64_t>> v;
        for (auto& [a, c] : reads) v.push_back({c, a});
        std::stable_sort(v.begin(), v.end(), [](auto& x, auto& y) { return x.first > y.first; });
        for (size_t k = 0; k < v.size() && k < SH; ++k) {
            shared_of[v[k].second] = uint32_t(k);
            m.sh_val[k] = input_value(v[k].second) & 1;
            m.sh_vld[k] = 1;
        }
    }

    // ---- placement state
    struct Cluster {
        std::vector<uint32_t> gates;      // program indices
        std::set<uint32_t> own_refs;      // local gate slots read through the window
        std::vector<uint64_t> imports;    // source keys
        std::vector<uint32_t> exports;    // local gate slots
    };
    struct Unit {
        std::map<uint64_t, uint32_t> data;      // input -> data slot
        std::map<uint64_t, uint32_t> shp;       // input -> shared port
        std::map<uint64_t, uint32_t> netin;     // remote source key -> net-in port
        uint32_t netout = 0;                     // pairs sent out
    };
    std::vector<Cluster> cl(size_t(U) * C);
    std::vector<Unit> un(U);
    std::vector<int64_t> cluster_of(n, -1);
    std::vector<uint32_t> slot_of(n, 0);
    // key: gates as their index, inputs as (1 << 63) | address
    auto gkey = [](uint32_t i) { return uint64_t(i); };
    auto ikey = [](uint64_t a) { return (uint64_t(1) << 63) | a; };
    std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>> home_data;   // input -> (unit, slot) where it was first put
    std::map<std::pair<uint64_t, uint32_t>, uint32_t> netout_pair;            // (source key, dest unit) -> out port
    std::map<std::pair<uint64_t, uint32_t>, uint32_t> provider_of;            // (source key, dest unit) -> sending unit
    std::unordered_map<uint64_t, std::vector<uint32_t>> holders;              // key -> units receiving it

    // Can gate i go into cluster x? If commit, also record everything.
    auto try_place = [&](uint32_t i, uint32_t x, bool commit) -> bool {
        Cluster& c = cl[x];
        const uint32_t u = x / C;
        if (c.gates.size() >= K) return false;
        std::set<uint32_t> own = c.own_refs;
        std::vector<uint64_t> imp = c.imports;
        std::map<uint32_t, std::set<uint32_t>> new_exports;   // cluster -> slots to export
        std::map<uint64_t, int> new_data;                     // input -> 1 (needs a data slot in u)
        std::set<uint64_t> new_shp, new_netin;
        std::map<uint32_t, uint32_t> new_netout;              // sending unit -> extra pairs
        std::map<uint64_t, uint32_t> new_provider;            // key -> sending unit
        const uint64_t ops[2] = {prog[i].l_addr, prog[i].r_addr};
        for (int q = 0; q < 2; ++q) {
            if (q == 1 && ops[1] == ops[0]) break;
            auto w = writer.find(ops[q]);
            if (w != writer.end()) {
                const uint32_t j = w->second;
                const int64_t cj = cluster_of[j];
                if (cj < 0) throw MapError("internal: operand placed after its reader");
                if (uint32_t(cj) == x) { own.insert(slot_of[j]); continue; }
                const uint64_t key = gkey(j);
                if (std::find(imp.begin(), imp.end(), key) == imp.end()) imp.push_back(key);
                // the source cluster must export it
                const Cluster& sc = cl[size_t(cj)];
                if (std::find(sc.exports.begin(), sc.exports.end(), slot_of[j]) == sc.exports.end()) new_exports[uint32_t(cj)].insert(slot_of[j]);
                const uint32_t su = uint32_t(cj) / C;
                if (su != u && !un[u].netin.count(key) && !new_netin.count(key)) {
                    // a unit that already receives it passes it on (the one with the most
                    // free outputs), so the source unit's outputs go to first deliveries;
                    // with no such unit, the source unit sends it
                    int prov = -1;
                    uint32_t best_free = 0;
                    if (auto h = holders.find(key); h != holders.end())
                        for (uint32_t hu : h->second) {
                            const uint32_t used = un[hu].netout + new_netout[hu];
                            if (hu != u && used < P && P - used > best_free) { best_free = P - used; prov = int(hu); }
                        }
                    if (prov < 0 && un[su].netout + new_netout[su] < P) prov = int(su);
                    if (prov < 0) return false;
                    new_netin.insert(key);
                    ++new_netout[uint32_t(prov)];
                    new_provider[key] = uint32_t(prov);
                }
                continue;
            }
            // an input
            const uint64_t a = ops[q], key = ikey(a);
            if (std::find(imp.begin(), imp.end(), key) == imp.end()) imp.push_back(key);
            if (un[u].data.count(a)) continue;
            if (shared_of.count(a) && (un[u].shp.count(a) || un[u].shp.size() + new_shp.size() < S)) {
                if (!un[u].shp.count(a)) new_shp.insert(a);
                continue;
            }
            new_data[a] = 1;   // a copy in this unit (inputs are configuration data)
        }
        if (own.size() + imp.size() > 16 || imp.size() > I) return false;
        for (auto& [sc, slots] : new_exports) {
            std::set<uint32_t> all(cl[sc].exports.begin(), cl[sc].exports.end());
            all.insert(slots.begin(), slots.end());
            if (all.size() > E) return false;
        }
        if (un[u].data.size() + new_data.size() > D) return false;
        if (un[u].shp.size() + new_shp.size() > S) return false;
        if (un[u].netin.size() + new_netin.size() > P) return false;
        for (auto& [su, k] : new_netout) if (un[su].netout + k > P) return false;
        if (!commit) return true;
        c.own_refs = own;
        c.imports = imp;
        for (auto& [sc, slots] : new_exports)
            for (uint32_t s : slots)
                if (std::find(cl[sc].exports.begin(), cl[sc].exports.end(), s) == cl[sc].exports.end()) cl[sc].exports.push_back(s);
        for (auto& [a, one] : new_data) {
            const uint32_t d = uint32_t(un[u].data.size());
            un[u].data[a] = d;
            home_data.emplace(a, std::make_pair(u, d));
        }
        for (uint64_t a : new_shp) { const uint32_t s = uint32_t(un[u].shp.size()); un[u].shp[a] = s; }
        for (uint64_t key : new_netin) {
            const uint32_t p = uint32_t(un[u].netin.size());
            un[u].netin[key] = p;
            const uint32_t su = new_provider.at(key);
            const uint32_t op = un[su].netout++;
            netout_pair[{key, u}] = op;
            provider_of[{key, u}] = su;
            holders[key].push_back(u);
            m.perm[su * P + op] = u * P + p;
        }
        cluster_of[i] = int64_t(x);
        slot_of[i] = uint32_t(c.gates.size());
        c.gates.push_back(i);
        return true;
    };

    m.perm.assign(prm.net_ports(), UINT32_MAX);
    // units: as the crossbar-unit compiler assigns them
    std::vector<uint32_t> unit_assign(n);
    {
        const auto flat = group::map_program(prog, input_value, group::Params{U, C * K, P, D, SH}, unit_cap);
        for (uint32_t i = 0; i < n; ++i) unit_assign[i] = flat.gate_of.at(prog[i].wb_addr).first;
    }
    // clusters, inside each unit
    std::vector<uint32_t> open(U);
    for (uint32_t u = 0; u < U; ++u) open[u] = u * C;
    auto place = [&](uint32_t i, uint32_t u) -> bool {
        if (try_place(i, open[u], true)) return true;
        for (uint64_t a : {prog[i].l_addr, prog[i].r_addr}) {   // the clusters holding its operands, in this unit
            auto w = writer.find(a);
            if (w == writer.end() || uint32_t(cluster_of[w->second]) / C != u) continue;
            if (try_place(i, uint32_t(cluster_of[w->second]), true)) return true;
        }
        for (uint32_t x = u * C; x < (u + 1) * C; ++x)   // the next empty cluster of the unit
            if (cl[x].gates.empty() && try_place(i, x, true)) { open[u] = x; return true; }
        for (uint32_t x = u * C; x < (u + 1) * C; ++x)   // any cluster of the unit with room
            if (try_place(i, x, true)) return true;
        // spill: the units holding its operands, then the nearest units, each
        // first through its open cluster, then any cluster with room
        std::vector<uint32_t> cand;
        for (uint64_t a : {prog[i].l_addr, prog[i].r_addr}) {
            auto w = writer.find(a);
            if (w != writer.end()) cand.push_back(uint32_t(cluster_of[w->second]) / C);
        }
        for (uint32_t d = 1; d < U; ++d) { cand.push_back((u + d) % U); cand.push_back((u + U - d) % U); }
        for (uint32_t v : cand) {
            if (v == u) continue;
            bool placed = try_place(i, open[v], true);
            for (uint32_t x = v * C; !placed && x < (v + 1) * C; ++x)
                if (try_place(i, x, true)) { placed = true; if (cl[x].gates.size() == 1) open[v] = x; }
            if (placed) { ++m.spilled; return true; }
        }
        return false;
    };
    // Logic duplication: when an operand's cluster has no export left, compute
    // that gate a second time (the same NAND of the same operands) near the
    // reader, and read the copy. The copy writes a fresh bit address.
    uint64_t fresh = 0;
    for (auto& ins : prog) fresh = std::max({fresh, ins.l_addr, ins.r_addr, ins.wb_addr});
    ++fresh;
    auto exports_full = [&](uint32_t j) {
        const Cluster& sc = cl[size_t(cluster_of[j])];
        return sc.exports.size() >= E && std::find(sc.exports.begin(), sc.exports.end(), slot_of[j]) == sc.exports.end();
    };
    // Copy g's export-starved operands (and theirs, depth levels down) into
    // cluster x, then put g there too. Copies write fresh bit addresses.
    std::function<bool(uint32_t, uint32_t, int)> in_cluster = [&](uint32_t g, uint32_t x, int depth) -> bool {
        if (try_place(g, x, true)) return true;
        if (depth == 0 || cl[x].gates.size() + 2 > K) return false;
        bool copied = false;
        for (int q = 0; q < 2; ++q) {
            const uint64_t a = q ? prog[g].r_addr : prog[g].l_addr;
            auto w = writer.find(a);
            if (w == writer.end() || uint32_t(cluster_of[w->second]) == x || !exports_full(w->second)) continue;
            NandInst copy = prog[w->second];
            copy.wb_addr = fresh++;
            const uint32_t c = uint32_t(prog.size());
            writer[copy.wb_addr] = c;
            prog.push_back(copy);
            cluster_of.push_back(-1);   // stays -1 (unused) if it cannot be placed
            slot_of.push_back(0);
            if (!in_cluster(c, x, depth - 1)) return false;
            if (prog[g].l_addr == a) prog[g].l_addr = copy.wb_addr;
            if (prog[g].r_addr == a) prog[g].r_addr = copy.wb_addr;
            copied = true;
        }
        return copied && try_place(g, x, true);
    };
    // Place gate i in unit u; failing that, with copies of export-starved
    // operands beside it, in each cluster in turn (every try undone if it fails).
    auto place_dup = [&](uint32_t i, uint32_t u, int depth) -> bool {
        if (place(i, u)) return true;
        const uint64_t l0 = prog[i].l_addr, r0 = prog[i].r_addr;
        for (uint32_t k = 0; k < U * C; ++k) {
            const uint32_t x = (u * C + k) % (U * C);
            if (cl[x].gates.size() + 2 > K) continue;
            auto saved = std::make_tuple(cl, un, cluster_of, slot_of, home_data, netout_pair, provider_of, holders, m.perm);
            if (in_cluster(i, x, depth)) { if (x / C != u) ++m.spilled; return true; }
            prog[i].l_addr = l0; prog[i].r_addr = r0;
            std::tie(cl, un, cluster_of, slot_of, home_data, netout_pair, provider_of, holders, m.perm) = std::move(saved);
            cluster_of.resize(prog.size(), -1);
            slot_of.resize(prog.size(), 0);
        }
        return false;
    };
    for (uint32_t i : order) {
        const bool placed = place_dup(i, unit_assign[i], 3);
        if (!placed) throw MapError("gate " + std::to_string(i) + " fits in no cluster of the group (window, import, export or port limits)");
    }
    for (size_t g = n; g < prog.size(); ++g) m.duplicated += cluster_of[g] >= 0;

    // ---- configuration
    m.units.assign(U, UnitCfg{std::vector<uint32_t>(C * K, 0), std::vector<uint32_t>(C * 16, 0), std::vector<uint32_t>(prm.NE(), 0),
                              std::vector<uint32_t>(S, 0), std::vector<uint32_t>(prm.XO(), 0), std::vector<uint8_t>(D, 0),
                              std::vector<uint8_t>(D, 0)});
    for (uint32_t u = 0; u < U; ++u) {
        for (auto& [a, d] : un[u].data) { m.units[u].dval[d] = input_value(a) & 1; m.units[u].dvld[d] = 1; }
        for (auto& [a, s] : un[u].shp) m.units[u].shs[s] = shared_of.at(a);
    }
    const uint32_t NE = prm.NE(), NI = prm.NI();
    auto export_index = [&](uint32_t x, uint32_t slot) {   // switch input of cluster x's export of local slot
        const auto& ex = cl[x].exports;
        const auto it = std::find(ex.begin(), ex.end(), slot);
        if (it == ex.end()) throw MapError("internal: missing export");
        return (x % C) * E + uint32_t(it - ex.begin());
    };
    for (uint32_t x = 0; x < U * C; ++x) {
        const Cluster& c = cl[x];
        const uint32_t u = x / C, lc = x % C;
        if (!c.gates.empty()) ++m.clusters_used;
        // window: own references first, then imports
        std::map<uint32_t, uint32_t> own_entry;
        std::map<uint64_t, uint32_t> imp_entry;
        uint32_t e = 0;
        for (uint32_t s : c.own_refs) { own_entry[s] = e; m.units[u].win[lc * 16 + e] = s; ++e; }
        for (uint32_t k = 0; k < c.imports.size(); ++k) {
            imp_entry[c.imports[k]] = e;
            m.units[u].win[lc * 16 + e] = 16 + k;
            ++e;
            // the import register's switch input
            const uint64_t key = c.imports[k];
            uint32_t sw;
            if (key >> 63) {
                const uint64_t a = key & ~(uint64_t(1) << 63);
                if (un[u].data.count(a)) sw = NE + un[u].data.at(a);
                else sw = NE + D + un[u].shp.at(a);
            } else {
                const uint32_t j = uint32_t(key), sx = uint32_t(cluster_of[j]);
                if (sx / C == u) sw = export_index(sx, slot_of[j]);
                else sw = NE + D + S + un[u].netin.at(key);
            }
            m.units[u].xs[lc * I + k] = sw | (1u << 31);
        }
        for (uint32_t k = 0; k < c.exports.size(); ++k) m.units[u].exs[lc * E + k] = c.exports[k];
        for (uint32_t gi = 0; gi < c.gates.size(); ++gi) {
            const uint32_t i = c.gates[gi];
            uint32_t sel[2] = {0, 0};
            const uint64_t ops[2] = {prog[i].l_addr, prog[i].r_addr};
            for (int q = 0; q < 2; ++q) {
                auto w = writer.find(ops[q]);
                if (w != writer.end() && uint32_t(cluster_of[w->second]) == x) { sel[q] = own_entry.at(slot_of[w->second]); ++m.local_reads; }
                else if (w != writer.end()) {
                    sel[q] = imp_entry.at(gkey(w->second));
                    if (uint32_t(cluster_of[w->second]) / C == u) ++m.cluster_reads; else ++m.unit_reads;
                } else { sel[q] = imp_entry.at(ikey(ops[q])); ++m.input_reads; }
            }
            m.units[u].gate[lc * K + gi] = sel[0] | (sel[1] << 4) | (1u << 31);
            m.gate_of[prog[i].wb_addr] = {u, lc * K + gi};
        }
    }
    // network outputs: each (source, destination unit) pair
    for (auto& [kp, op] : netout_pair) {
        const uint32_t j = uint32_t(kp.first), sx = uint32_t(cluster_of[j]);
        const uint32_t pu = provider_of.at(kp);
        const uint32_t src = pu == sx / C ? export_index(sx, slot_of[j])            // the source unit: an export
                                          : NE + D + S + un[pu].netin.at(kp.first);   // a relay: its network input
        m.units[pu].xs[NI + op] = src | (1u << 31);
    }
    for (uint32_t u = 0; u < U; ++u) {
        m.max_netin = std::max<uint32_t>(m.max_netin, uint32_t(un[u].netin.size()));
        m.max_netout = std::max(m.max_netout, un[u].netout);
        bool any = false;
        for (uint32_t c = 0; c < C; ++c) any |= !cl[u * C + c].gates.empty();
        m.units_used += any;
    }
    // route the network
    std::vector<uint8_t> taken(prm.net_ports(), 0);
    for (uint32_t x : m.perm) if (x != UINT32_MAX) taken[x] = 1;
    uint32_t fo = 0;
    for (auto& x : m.perm) if (x == UINT32_MAX) { while (taken[fo]) ++fo; x = fo; taken[fo] = 1; }
    group::benes_route(m.perm, m.net_bits);
    size_t at = 0;
    if (group::benes_apply(m.net_bits, at, prm.net_ports()) != m.perm) throw MapError("internal: network routing check failed");
    return m;
}

// ---- cycle model: the RTL's registers, cycle for cycle
struct ModelResult { std::vector<std::vector<uint8_t>> gval; uint32_t cycles = 0; };

inline ModelResult run_model(const Mapping& m, uint32_t max_cycles = 1u << 20) {
    const Params& p = m.prm;
    const uint32_t U = p.units, C = p.C, K = p.K, I = p.I, E = p.E, S = p.S, D = p.D, P = p.P;
    const uint32_t G = C * K, NI = p.NI(), NE = p.NE(), XO = p.XO();
    ModelResult r;
    r.gval.assign(U, std::vector<uint8_t>(G, 0));
    std::vector<std::vector<uint8_t>> gf(U, std::vector<uint8_t>(G, 0)), iv(U, std::vector<uint8_t>(NI, 0)), id(U, std::vector<uint8_t>(NI, 0)),
        ov(U, std::vector<uint8_t>(P, 0)), od(U, std::vector<uint8_t>(P, 0));
    auto done = [&] {
        for (uint32_t u = 0; u < U; ++u)
            for (uint32_t g = 0; g < G; ++g) if ((m.units[u].gate[g] >> 31) && !gf[u][g]) return false;
        return true;
    };
    uint32_t idle = 0;
    while (!done()) {
        if (r.cycles >= max_cycles) throw MapError("the configured group never finishes");
        // network inputs: the other units' output registers through the network
        std::vector<uint8_t> nv(p.net_ports(), 0), nd(p.net_ports(), 0);
        for (uint32_t u = 0; u < U; ++u)
            for (uint32_t q = 0; q < P; ++q) { nv[m.perm[u * P + q]] = ov[u][q]; nd[m.perm[u * P + q]] = od[u][q]; }
        auto ng = r.gval;
        auto ngf = gf;
        auto niv = iv, nid = id, nov = ov, nod = od;
        bool fired = false;
        for (uint32_t u = 0; u < U; ++u) {
            const auto& cfg = m.units[u];
            auto window = [&](uint32_t c, uint32_t e, uint8_t& v, uint8_t& f) {
                const uint32_t s = cfg.win[c * 16 + e] & 31;
                v = 0; f = 0;
                if (s < K) { v = r.gval[u][c * K + s]; f = gf[u][c * K + s]; }
                else if (s >= 16 && s - 16 < I) { v = iv[u][c * I + s - 16]; f = id[u][c * I + s - 16]; }
            };
            for (uint32_t g = 0; g < G; ++g) {
                const uint32_t w = cfg.gate[g];
                if (!(w >> 31) || gf[u][g]) continue;
                uint8_t a, fa, b, fb;
                window(g / K, w & 15, a, fa);
                window(g / K, (w >> 4) & 15, b, fb);
                if (fa && fb) { ng[u][g] = uint8_t(!(a & b)); ngf[u][g] = 1; fired = true; }
            }
            auto xin = [&](uint32_t s, uint8_t& v, uint8_t& f) {
                v = 0; f = 0;
                if (s < NE) {
                    const uint32_t c = s / E, g = c * K + (cfg.exs[s] & 15);
                    v = r.gval[u][g]; f = gf[u][g];
                } else if (s < NE + D) { v = cfg.dval[s - NE]; f = cfg.dvld[s - NE]; }
                else if (s < NE + D + S) { const uint32_t b = cfg.shs[s - NE - D] & 1023; if (b < p.SH) { v = m.sh_val[b]; f = m.sh_vld[b]; } }
                else if (s < NE + D + S + P) { v = nv[u * P + (s - NE - D - S)]; f = nd[u * P + (s - NE - D - S)]; }
                else if (s == NE + D + S + P) { v = 0; f = 1; }
                else if (s == NE + D + S + P + 1) { v = 1; f = 1; }
            };
            for (uint32_t o = 0; o < XO; ++o) {
                uint8_t v = 0, f = 0;
                if (cfg.xs[o] >> 31) xin(cfg.xs[o] & 511, v, f);
                if (o < NI) { niv[u][o] = v; nid[u][o] = f; } else { nov[u][o - NI] = v; nod[u][o - NI] = f; }
            }
        }
        r.gval.swap(ng); gf.swap(ngf); iv.swap(niv); id.swap(nid); ov.swap(nov); od.swap(nod);
        ++r.cycles;
        idle = fired ? 0 : idle + 1;
        if (idle > 8) throw MapError("the configured group stalls (an operand never becomes valid)");
    }
    return r;
}

}  // namespace brians_arch::group_hier
