// BriansChip testbench (Verilator).
//
//   Vbrians_chip +elf=prog.elf [+elf=...] [+gpu] [+hbmlat=N] [+maxcycles=N] [+verbose]
//   Vbrians_chip +bin=image@0x80000000 [+bin=...] [+input=TEXT] [+input_after=TEXT]
//                [+exit_on=TEXT] [+stall=N] [+maxcycles=N] [+verbose]
//
// +bin loads raw images (several make one run; e.g. OpenSBI's fw_payload.bin).
// +input types TEXT into the UART (\n for a newline) once +input_after has
// appeared on the console (or at once). +exit_on ends the run as a pass when
// the console prints TEXT. +stall=N fails a run in which no instruction
// retires for N cycles (default 200000; 0 = never, for an idle OS).
// +fail_on=TEXT ends it as a failure (e.g. "Kernel panic").
//
// Long runs (builds with TB_SAVABLE: make boot-sim): +save=FILE writes the whole
// machine (chip, HBM, console) to FILE every +save_every=N cycles, keeping the
// one before as FILE.1, and on SIGINT, SIGTERM or SIGHUP, which then end the run with
// exit status 3. +restore=FILE goes on from there, cycle for cycle (no +elf or
// +bin needed); it takes a file of the same build only.
//
// Each ELF runs on a fresh chip: the image is placed in the HBM model, reset is
// released, and every hart starts in the boot ROM and jumps to 0x8000_0000.
// A run ends when the program writes the test-status device (pass/fail) or
// riscv-tests' tohost word.
//
// HBM model: one per pseudo-channel port. Each takes one request per cycle
// (up to 64 queued), performs it in order, and answers a read after
// +hbmlat cycles (default 100), one answer per cycle.
//
// +gpu: before the run, the testbench compiles one GPU program per group
// (a 64-bit carry-lookahead adder of random inputs, with the BriansArch
// group compiler) and places a job table at 0x9000_0000 for sw/gpu_demo.c:
//   u64 magic 0x42524E4348495021, u64 jobs
//   per job: u64 group, cfg (address of (addr,data) pairs), count, units,
//            a, b, map (64 x u32: (unit << 16) | gate of sum bit i),
//            result (where the program puts the readback)
#include "Vbrians_chip.h"
#include "verilated.h"
#ifdef TB_SAVABLE
#include "verilated_save.h"
#endif

#include "group_mapper_hier.hpp"
#include "isa_lifter.hpp"

#include <array>
#include <chrono>
#include <csignal>
#include <cstring>
#include <type_traits>
#include <cstdio>
#include <deque>
#include <fstream>
#include <memory>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

#ifndef TB_GROUPS
#define TB_GROUPS 2
#endif
#ifndef TB_UNITS
#define TB_UNITS 32
#endif
#ifndef TB_NCH
#define TB_NCH 4
#endif
#ifndef TB_TW
#define TB_TW 4
#endif

using namespace brians_arch;
using Line = std::array<uint8_t, 64>;

static constexpr uint64_t RAM_BASE = 0x80000000ull;
static constexpr uint64_t BLOB = 0x90000000ull;

struct Memory {
    std::unordered_map<uint64_t, Line> lines;   // global line number -> bytes
    Line& line(uint64_t ln) {
        auto it = lines.find(ln);
        if (it == lines.end()) { Line z{}; it = lines.emplace(ln, z).first; }
        return it->second;
    }
    void write(uint64_t a, const void* p, size_t n) {
        const uint8_t* b = static_cast<const uint8_t*>(p);
        for (size_t i = 0; i < n; ++i) line((a - RAM_BASE) >> 6)[(a - RAM_BASE) & 63] = b[i], ++a;
    }
    void w64(uint64_t a, uint64_t v) { write(a, &v, 8); }
};

static bool load_elf(const std::string& path, Memory& mem, uint64_t& tohost) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    auto rd = [&](size_t off, unsigned n) {
        uint64_t v = 0;
        for (unsigned i = 0; i < n; ++i) v |= uint64_t(b.at(off + i)) << (8 * i);
        return v;
    };
    if (b.size() < 64 || b[0] != 0x7F || b[1] != 'E' || b[4] != 2) return false;
    uint64_t phoff = rd(0x20, 8), shoff = rd(0x28, 8);
    unsigned phnum = unsigned(rd(0x38, 2)), shnum = unsigned(rd(0x3C, 2));
    for (unsigned i = 0; i < phnum; ++i) {
        size_t ph = size_t(phoff) + 56 * i;
        if (rd(ph, 4) != 1) continue;
        uint64_t off = rd(ph + 8, 8), paddr = rd(ph + 24, 8), filesz = rd(ph + 32, 8);
        if (filesz) mem.write(paddr, &b.at(size_t(off)), size_t(filesz));
    }
    tohost = 0;
    for (unsigned i = 0; i < shnum; ++i) {
        size_t sh = size_t(shoff) + 64 * i;
        if (rd(sh + 4, 4) != 2) continue;
        uint64_t off = rd(sh + 24, 8), size = rd(sh + 32, 8);
        unsigned link = unsigned(rd(sh + 40, 4));
        uint64_t stroff = rd(size_t(shoff) + 64 * link + 24, 8);
        for (uint64_t s = 0; s + 24 <= size; s += 24) {
            const char* name = reinterpret_cast<const char*>(&b.at(size_t(stroff + rd(size_t(off + s), 4))));
            if (std::string(name) == "tohost") tohost = rd(size_t(off + s + 8), 8);
        }
    }
    return true;
}

// The GPU jobs: one 64-bit adder per group, compiled for that group.
static void make_gpu_jobs(Memory& mem, std::mt19937_64& rng) {
    uint64_t at = BLOB + 0x1000;
    mem.w64(BLOB, 0x42524E4348495021ull);
    mem.w64(BLOB + 8, TB_GROUPS);
    for (int j = 0; j < TB_GROUPS; ++j) {
        const uint64_t a = rng(), b = rng();
        std::vector<NandInst> prog;
        std::vector<uint64_t> A(64), B(64);
        for (int i = 0; i < 64; ++i) { A[size_t(i)] = uint64_t(i); B[size_t(i)] = uint64_t(64 + i); }
        uint64_t next = 1u << 20;
        auto sum = MultiIsaLifter::emit_cla_adder(prog, 1, A, B, 100000, [&] { return next++; });
        auto val = [&](uint64_t x) -> uint8_t {
            if (x < 64) return uint8_t((a >> x) & 1);
            if (x < 128) return uint8_t((b >> (x - 64)) & 1);
            return 0;
        };
        group_hier::Params prm;
        prm.units = TB_UNITS;
        const auto m = group_hier::map_program(prog, val, prm);
        std::vector<std::pair<uint32_t, uint32_t>> cfg;
        for (auto& [ad, d] : m.config_writes()) if (d) cfg.push_back({ad, d});
        const uint64_t cfg_at = at;
        for (auto& [ad, d] : cfg) { mem.w64(at, uint64_t(ad) | (uint64_t(d) << 32)); at += 8; }
        at = (at + 63) & ~63ull;
        const uint64_t map_at = at;
        for (int i = 0; i < 64; ++i) {
            const auto [u, g] = m.gate_of.at(sum[size_t(i)]);
            uint32_t e = (u << 16) | g;
            mem.write(at, &e, 4);
            at += 4;
        }
        at = (at + 63) & ~63ull;
        const uint64_t res_at = at;
        at += uint64_t(TB_UNITS) * 8 * 4;
        at = (at + 63) & ~63ull;
        const uint64_t e = BLOB + 16 + uint64_t(j) * 64;
        mem.w64(e + 0, uint64_t(j));
        mem.w64(e + 8, cfg_at);
        mem.w64(e + 16, cfg.size());
        mem.w64(e + 24, TB_UNITS);
        mem.w64(e + 32, a);
        mem.w64(e + 40, b);
        mem.w64(e + 48, map_at);
        mem.w64(e + 56, res_at);
        std::printf("  GPU job %d: group %d, %zu gates, %zu configuration words, %u units used; %016llx + %016llx\n", j, j,
                    prog.size(), cfg.size(), m.units_used, (unsigned long long)a, (unsigned long long)b);
    }
}

struct Pending { uint64_t ready; uint32_t tag; Line data; };

// bit access to a Verilator port: a plain integer or a VlWide word array
template <class T> static uint32_t get_bit(const T& w, unsigned i) {
    if constexpr (std::is_integral_v<T>) return unsigned((uint64_t(w) >> i) & 1u);
    else return (w[i / 32] >> (i % 32)) & 1u;
}
template <class T> static void set_bit(T& w, unsigned i, unsigned v) {
    if constexpr (std::is_integral_v<T>) {
        if (v) w = T(w | (T(1) << i)); else w = T(w & ~(T(1) << i));
    } else {
        if (v) w[i / 32] |= (1u << (i % 32)); else w[i / 32] &= ~(1u << (i % 32));
    }
}
template <class T> static uint64_t get_field(const T& w, unsigned lo, unsigned n) {
    uint64_t v = 0;
    for (unsigned i = 0; i < n; ++i) v |= uint64_t(get_bit(w, lo + i)) << i;
    return v;
}

struct Result { bool pass = false, stopped = false; uint64_t cycles = 0; std::string why, uart; };

struct Options {
    bool gpu = false, verbose = false;
    uint64_t lat = 100, max_cycles = 5000000, stall = 200000;
    std::string input, input_after, exit_on, fail_on, save, restore;
    uint64_t save_every = 20000000;
};

static volatile std::sig_atomic_t g_stop = 0;
extern "C" void on_stop(int) { g_stop = 1; }

static bool ends_with(const std::string& s, const std::string& t) {
    return !t.empty() && s.size() >= t.size() && s.compare(s.size() - t.size(), std::string::npos, t) == 0;
}

#ifdef TB_SAVABLE
// Everything a run holds outside the model.
struct Machine {
    Memory& mem;
    std::vector<std::deque<Pending>>& q;
    std::string& uart;
    uint64_t &cycle, &last_progress, &last_minstret, &input_pos, &lat;
    bool& input_go;
};
static constexpr uint64_t SAVE_MAGIC = 0x3150414E53435242ull;   // "BRCSNAP1"

static bool save_machine(const std::string& path, Machine m, Vbrians_chip& top) {
    const std::string tmp = path + ".tmp";
    {
        VerilatedSave f;
        f.open(tmp);
        if (!f.isOpen()) return false;
        auto u = [&](uint64_t v) { f.write(&v, 8); };
        u(SAVE_MAGIC);
        for (uint64_t v : {m.cycle, m.last_progress, m.last_minstret, m.input_pos, m.lat, uint64_t(m.input_go)}) u(v);
        u(m.uart.size());
        f.write(m.uart.data(), m.uart.size());
        for (auto& d : m.q) {
            u(d.size());
            for (auto& p : d) { u(p.ready); u(p.tag); f.write(p.data.data(), 64); }
        }
        u(m.mem.lines.size());
        for (auto& [ln, l] : m.mem.lines) { u(ln); f.write(l.data(), 64); }
        f << top;
        u(SAVE_MAGIC);
        f.close();
    }
    std::rename(path.c_str(), (path + ".1").c_str());           // none the first time
    return std::rename(tmp.c_str(), path.c_str()) == 0;
}

static bool restore_machine(const std::string& path, Machine m, Vbrians_chip& top) {
    VerilatedRestore f;
    f.open(path);
    if (!f.isOpen()) return false;
    auto u = [&] { uint64_t v = 0; f.read(&v, 8); return v; };
    if (u() != SAVE_MAGIC) return false;
    m.cycle = u(); m.last_progress = u(); m.last_minstret = u(); m.input_pos = u(); m.lat = u(); m.input_go = u() != 0;
    m.uart.resize(size_t(u()));
    f.read(m.uart.data(), m.uart.size());
    for (auto& d : m.q) {
        d.resize(size_t(u()));
        for (auto& p : d) { p.ready = u(); p.tag = uint32_t(u()); f.read(p.data.data(), 64); }
    }
    m.mem.lines.clear();
    for (uint64_t n = u(); n; --n) { const uint64_t ln = u(); f.read(m.mem.line(ln).data(), 64); }
    f >> top;                                                    // ends the program if the build differs
    return u() == SAVE_MAGIC;
}
#endif

static bool load_bin(const std::string& spec, Memory& mem) {
    const size_t at = spec.rfind('@');
    if (at == std::string::npos) return false;
    const uint64_t addr = std::stoull(spec.substr(at + 1), nullptr, 0);
    std::FILE* f = std::fopen(spec.substr(0, at).c_str(), "rb");
    if (!f) return false;
    std::vector<uint8_t> buf(1 << 20);
    uint64_t a = addr;
    size_t n;
    while ((n = std::fread(buf.data(), 1, buf.size(), f)) > 0) { mem.write(a, buf.data(), n); a += n; }
    std::fclose(f);
    return addr >= RAM_BASE;
}

static Result run(const std::vector<std::string>& elfs, const std::vector<std::string>& bins, const Options& o) {
    Result r;
    Memory mem;
    uint64_t tohost = 0;
    const bool gpu = o.gpu, verbose = o.verbose;
    uint64_t lat = o.lat;
    const uint64_t max_cycles = o.max_cycles;
    for (auto& e : elfs)
        if (!load_elf(e, mem, tohost)) { r.why = "cannot load " + e; return r; }
    for (auto& b : bins)
        if (!load_bin(b, mem)) { r.why = "cannot load " + b + " (FILE@ADDR, ADDR in RAM)"; return r; }
    std::string input = o.input;
    for (size_t i; (i = input.find("\\n")) != std::string::npos;) input.replace(i, 2, "\n");
    uint64_t input_pos = 0;
    bool input_go = o.input_after.empty();
    std::mt19937_64 rng(2026);
    if (gpu) make_gpu_jobs(mem, rng);

    auto top = std::make_unique<Vbrians_chip>();
    std::vector<std::deque<Pending>> q(TB_NCH);
    uint64_t cycle = 0, last_progress = 0;
    uint64_t last_minstret = 0;

    constexpr unsigned CAW = 35 - 6 - __builtin_ctz(TB_NCH);   // 32 GB of HBM

    top->rst_n = 0;
    top->clk = 0;
    for (int c = 0; c < TB_NCH; ++c) top->hbm_req_ready |= (1u << c);
    top->eval();
    for (int i = 0; i < 4; ++i) { top->clk = 1; top->eval(); top->clk = 0; top->eval(); }
    top->rst_n = 1;

#ifdef TB_SAVABLE
    Machine self{mem, q, r.uart, cycle, last_progress, last_minstret, input_pos, lat, input_go};
    if (!o.restore.empty()) {
        if (!restore_machine(o.restore, self, *top)) { r.why = "cannot restore " + o.restore; return r; }
        std::printf("%s\n[continuing from cycle %llu; the console so far is above]\n", r.uart.c_str(), (unsigned long long)cycle);
        std::fflush(stdout);
    }
    const auto t0 = std::chrono::steady_clock::now();
    const uint64_t c0 = cycle;
#endif

    while (cycle < max_cycles) {
#ifdef TB_SAVABLE
        if (!o.save.empty() && (g_stop || (cycle != c0 && cycle % o.save_every == 0))) {
            const bool ok = save_machine(o.save, self, *top);
            const double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
            std::fprintf(stderr, "[%s at cycle %llu, %llu instructions; %.0f cycles/s]\n", ok ? "saved" : "SAVE FAILED",
                         (unsigned long long)cycle, (unsigned long long)last_minstret, s > 0 ? double(cycle - c0) / s : 0.0);
        }
#endif
        if (g_stop) { r.why = o.save.empty() ? "stopped" : "stopped; +restore goes on from here"; r.stopped = true; r.cycles = cycle; return r; }
        // answers due this cycle (one per channel)
        top->hbm_rsp_valid = 0;
        for (int c = 0; c < TB_NCH; ++c) {
            if (!q[size_t(c)].empty() && q[size_t(c)].front().ready <= cycle) {
                const Pending& p = q[size_t(c)].front();
                top->hbm_rsp_valid |= (1u << c);
                for (unsigned i = 0; i < TB_TW; ++i) set_bit(top->hbm_rsp_tag, unsigned(c) * TB_TW + i, (p.tag >> i) & 1);
                std::memcpy(reinterpret_cast<uint8_t*>(&top->hbm_rsp_rdata[0]) + 64 * c, p.data.data(), 64);
            }
        }
        top->clk = 0;
        top->eval();
        // requests taken at this edge (valid && ready)
        const uint32_t valid = uint32_t(get_field(top->hbm_req_valid, 0, TB_NCH)) & uint32_t(get_field(top->hbm_req_ready, 0, TB_NCH));
        for (int c = 0; c < TB_NCH; ++c) {
            if (!((valid >> c) & 1)) continue;
            const bool we = (top->hbm_req_we >> c) & 1;
            const uint64_t caddr = get_field(top->hbm_req_addr, unsigned(c) * CAW, CAW);
            const uint32_t tag = uint32_t(get_field(top->hbm_req_tag, unsigned(c) * TB_TW, TB_TW));
            const uint64_t ln = caddr * TB_NCH + uint64_t(c);
            Line& L = mem.line(ln);
            if (we) {
                const uint8_t* wd = reinterpret_cast<const uint8_t*>(&top->hbm_req_wdata[0]) + 64 * c;
                for (unsigned byte = 0; byte < 64; ++byte)
                    if (get_bit(top->hbm_req_wmask, unsigned(c) * 64 + byte)) L[byte] = wd[byte];
                const uint64_t a = RAM_BASE + ln * 64;
                if (tohost && (tohost >> 6) == (a >> 6)) {
                    uint32_t v;
                    std::memcpy(&v, &L[tohost & 63], 4);
                    if (v) {
                        r.pass = v == 1;
                        if (!r.pass) r.why = "tohost reports failure in test " + std::to_string(v >> 1);
                        r.cycles = cycle;
                        return r;
                    }
                }
            } else {
                q[size_t(c)].push_back({cycle + lat, tag, L});
            }
        }
        for (int c = 0; c < TB_NCH; ++c)
            if ((top->hbm_rsp_valid >> c) & 1) q[size_t(c)].pop_front();
        top->clk = 1;
        top->eval();
        ++cycle;
        for (int c = 0; c < TB_NCH; ++c) {
            if (q[size_t(c)].size() >= 64) top->hbm_req_ready &= ~(1u << c);
            else top->hbm_req_ready |= (1u << c);
        }
        if (top->uart_tx_valid) {
            r.uart += char(top->uart_tx_data);
            if (verbose) { std::putchar(char(top->uart_tx_data)); std::fflush(stdout); }
            if (!input_go && ends_with(r.uart, o.input_after)) input_go = true;
            if (ends_with(r.uart, o.exit_on)) { r.pass = true; r.cycles = cycle; return r; }
            if (ends_with(r.uart, o.fail_on)) { r.why = "the console printed \"" + o.fail_on + "\""; r.cycles = cycle; return r; }
        }
        // UART input: offer the next byte; it is taken when the UART is ready
        if (top->uart_rx_valid && top->uart_rx_ready) ++input_pos;
        top->uart_rx_valid = input_go && input_pos < input.size();
        top->uart_rx_data  = input_pos < input.size() ? uint8_t(input[input_pos]) : 0;
        if (top->exit_valid) {
            r.pass = top->exit_code == 0;
            if (!r.pass) r.why = "test status reports failure code " + std::to_string(top->exit_code);
            r.cycles = cycle;
            return r;
        }
        uint64_t mi = 0;
        for (int h = 0; h < 4; ++h) mi += top->minstret[h];
        if (mi != last_minstret) { last_minstret = mi; last_progress = cycle; }
        if (o.stall && cycle - last_progress > o.stall) {
            r.why = "no instruction retired for " + std::to_string(o.stall) + " cycles"; r.cycles = cycle; return r;
        }
    }
    r.why = "cycle limit reached";
    r.cycles = cycle;
    return r;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::vector<std::string> elfs, bins;
    Options o;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a.rfind("+elf=", 0) == 0) elfs.push_back(a.substr(5));
        else if (a.rfind("+bin=", 0) == 0) bins.push_back(a.substr(5));
        else if (a == "+gpu") o.gpu = true;
        else if (a == "+verbose") o.verbose = true;
        else if (a.rfind("+hbmlat=", 0) == 0) o.lat = std::stoull(a.substr(8));
        else if (a.rfind("+maxcycles=", 0) == 0) o.max_cycles = std::stoull(a.substr(11));
        else if (a.rfind("+stall=", 0) == 0) o.stall = std::stoull(a.substr(7));
        else if (a.rfind("+input=", 0) == 0) o.input = a.substr(7);
        else if (a.rfind("+input_after=", 0) == 0) o.input_after = a.substr(13);
        else if (a.rfind("+exit_on=", 0) == 0) o.exit_on = a.substr(9);
        else if (a.rfind("+fail_on=", 0) == 0) o.fail_on = a.substr(9);
#ifdef TB_SAVABLE
        else if (a.rfind("+save=", 0) == 0) o.save = a.substr(6);
        else if (a.rfind("+save_every=", 0) == 0) o.save_every = std::max<uint64_t>(1, std::stoull(a.substr(12)));
        else if (a.rfind("+restore=", 0) == 0) o.restore = a.substr(9);
#endif
    }
    if (!o.save.empty()) { std::signal(SIGINT, on_stop); std::signal(SIGTERM, on_stop); std::signal(SIGHUP, on_stop); }
    // each ELF is its own run; +bin images (with any ELFs given alongside) make one run
    std::vector<std::vector<std::string>> runs;
    if (bins.empty() && o.restore.empty()) for (auto& e : elfs) runs.push_back({e});
    else runs.push_back(elfs);
    const bool verbose = o.verbose, gpu = o.gpu;
    int fails = 0;
    for (auto& re : runs) {
        const Result r = run(re, bins.empty() ? std::vector<std::string>{} : bins, o);
        const std::string e = !re.empty() ? re[0] : !bins.empty() ? bins[0] : o.restore;
        std::string name = e.substr(e.find_last_of('/') + 1);
        std::printf("%-28s %s  %llu cycles%s%s\n", name.c_str(), r.pass ? "PASS" : r.stopped ? "SAVED" : "FAIL", (unsigned long long)r.cycles,
                    r.why.empty() ? "" : "  ", r.why.c_str());
        if (!verbose && !r.uart.empty() && (gpu || !r.pass)) std::printf("%s", r.uart.c_str());
        if (r.stopped) return 3;
        fails += !r.pass;
    }
    std::printf("%zu runs, %d failures\n", runs.size(), fails);
    if (runs.empty()) return 2;   // nothing ran: not a pass
    if (!fails) std::printf("ALL TESTS PASSED\n");
    return fails ? 1 : 0;
}
