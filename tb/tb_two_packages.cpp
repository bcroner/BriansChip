// Both packages end to end (tb/two_packages.sv).
//
//   Vtwo_packages omni0.elf omni1.elf arch.elf [+lat=N] [+jitter=N] [+ppm=FILE] [+maxcycles=N]
//
// Five 32 GB memories, each answering a read after lat .. lat + jitter cycles.
// Passes when both CPU programs pass, and each screen, decoded from its TMDS
// signal, shows exactly the frame in memory, and the picture the two GPUs drew
// together (screen 0) equals the one BWGFGPU 1 drew alone (screen 1).
#include "Vtwo_packages.h"
#include "verilated.h"
#include "group_mapper_hier.hpp"
#include "isa_lifter.hpp"

#include <array>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

#ifndef TB_NCH
#define TB_NCH 4
#endif
#ifndef TB_UNITS
#define TB_UNITS 32
#endif
using namespace brians_arch;
using Line = std::array<uint32_t, 16>;
static constexpr uint64_t BASE = 0x80000000ull, SIZE = 32ull << 30;
static constexpr int W = 64, H = 48, NMEM = 5;
static const char* const NAME[3] = {"BriansOmnibus 0", "BriansOmnibus 1", "BriansArch die"};

struct Memory {
    std::unordered_map<uint64_t, Line> lines;
    Line& line(uint64_t n) { return lines[n]; }              // zero when first touched
    void write(uint64_t a, const void* p, size_t n) {
        auto* b = static_cast<const uint8_t*>(p);
        for (size_t i = 0; i < n; ++i, ++a) reinterpret_cast<uint8_t*>(line((a - BASE) >> 6).data())[a & 63] = b[i];
    }
    void w64(uint64_t a, uint64_t v) { write(a, &v, 8); }
    uint32_t r32(uint64_t a) { return line((a - BASE) >> 6)[(a & 63) / 4]; }
};

static bool load_elf(const std::string& path, Memory& m) {
    std::ifstream f(path, std::ios::binary);
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    auto rd = [&](size_t o, unsigned n) { uint64_t v = 0; for (unsigned i = 0; i < n; ++i) v |= uint64_t(b.at(o + i)) << (8 * i); return v; };
    if (b.size() < 64 || b[0] != 0x7F || b[1] != 'E') return false;
    const uint64_t ph = rd(0x20, 8);
    for (unsigned i = 0; i < rd(0x38, 2); ++i) {
        const size_t p = size_t(ph) + 56 * i;
        if (rd(p, 4) == 1 && rd(p + 32, 8)) m.write(rd(p + 24, 8), &b.at(size_t(rd(p + 8, 8))), size_t(rd(p + 32, 8)));
    }
    return true;
}

// One 64-bit adder compiled for BriansArch group 0; same table as tb_chip.cpp, read by sw/pkg2/omni0.c
static void make_job(Memory& mem) {
    std::mt19937_64 rng(2026);
    const uint64_t a = rng(), b = rng(), blob = 0x90000000ull;
    std::vector<NandInst> prog;
    std::vector<uint64_t> A(64), B(64);
    for (int i = 0; i < 64; ++i) { A[size_t(i)] = uint64_t(i); B[size_t(i)] = uint64_t(64 + i); }
    uint64_t next = 1u << 20;
    auto sum = MultiIsaLifter::emit_cla_adder(prog, 1, A, B, 100000, [&] { return next++; });
    auto val = [&](uint64_t x) -> uint8_t { return x < 64 ? (a >> x) & 1 : x < 128 ? (b >> (x - 64)) & 1 : 0; };
    group_hier::Params prm;
    prm.units = TB_UNITS;
    const auto m = group_hier::map_program(prog, val, prm);
    uint64_t at = blob + 0x1000, count = 0;
    const uint64_t cfg = at;
    for (auto& [ad, d] : m.config_writes()) if (d) { mem.w64(at, uint64_t(ad) | (uint64_t(d) << 32)); at += 8; ++count; }
    at = (at + 63) & ~63ull;
    const uint64_t map = at;
    for (int i = 0; i < 64; ++i, at += 4) { const auto [u, g] = m.gate_of.at(sum[size_t(i)]); const uint32_t e = (u << 16) | g; mem.write(at, &e, 4); }
    const uint64_t job[] = {0x42524E4348495021ull, 1, 0, cfg, count, TB_UNITS, a, b, map, (at + 63) & ~63ull};
    mem.write(blob, job, sizeof job);
}

struct Screen {                                              // a TMDS receiver
    std::vector<uint32_t> px;
    std::vector<std::vector<uint32_t>> frames;
    int last_vs = 0;
    static uint32_t dec(uint32_t s) {
        const uint32_t q = (s >> 9 & 1) ? ~s & 0xFF : s & 0xFF;
        uint32_t d = q & 1;
        for (int i = 1; i < 8; ++i) d |= (((q >> i ^ q >> (i - 1)) & 1) ^ !(s >> 8 & 1)) << i;
        return d;
    }
    void clock(int vs, int de, uint32_t c0, uint32_t c1, uint32_t c2) {
        if (de) px.push_back(dec(c2) | dec(c1) << 8 | dec(c0) << 16);
        if (vs && !last_vs) { if (px.size() == size_t(W * H)) frames.push_back(px); px.clear(); }
        last_vs = vs;
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::vector<std::string> elf;
    std::string ppm;
    uint64_t lat = 60, jitter = 40, maxc = 20000000;
    for (int i = 1; i < argc; ++i) {
        const std::string s = argv[i];
        if (s.rfind("+lat=", 0) == 0) lat = std::stoull(s.substr(5));
        else if (s.rfind("+jitter=", 0) == 0) jitter = std::stoull(s.substr(8));
        else if (s.rfind("+maxcycles=", 0) == 0) maxc = std::stoull(s.substr(11));
        else if (s.rfind("+ppm=", 0) == 0) ppm = s.substr(5);
        else elf.push_back(s);
    }
    std::array<Memory, NMEM> mem;                            // 0, 1 BriansOmnibus, 2, 3 BWGFGPU, 4 BriansArch
    if (elf.size() != 3 || !load_elf(elf[0], mem[0]) || !load_elf(elf[1], mem[1]) || !load_elf(elf[2], mem[4])) {
        std::printf("usage: %s omni0.elf omni1.elf arch.elf\n", argv[0]);
        return 2;
    }
    make_job(mem[4]);

    auto t = std::make_unique<Vtwo_packages>();
    struct Rd { uint64_t due; uint8_t tag; Line d; };
    std::deque<Rd> q[NMEM][TB_NCH];
    std::mt19937 rng(7);
    std::string line[3];
    Screen scr[2];
    uint64_t cyc = 0, reads[NMEM] = {}, writes[NMEM] = {}, ended = 0;
    bool done[3] = {}, ok = true;
    auto fail = [&](const std::string& why) { std::printf("FAIL: %s (cycle %llu)\n", why.c_str(), (unsigned long long)cyc); ok = false; };
    t->rst_n = 0; t->clk = 0; t->eval();
    for (int i = 0; i < 4; ++i) { t->clk = 1; t->eval(); t->clk = 0; t->eval(); }
    t->rst_n = 1;
    for (; cyc < maxc && ok; ++cyc) {
        uint32_t rv = 0;
        for (int m = 0; m < NMEM; ++m)
            for (int c = 0; c < TB_NCH; ++c)
                if (!q[m][c].empty() && q[m][c].front().due <= cyc) {
                    const int k = m * TB_NCH + c;
                    rv |= 1u << k;
                    std::memcpy(&t->mem_rsp_rdata[16 * k], q[m][c].front().d.data(), 64);
                    reinterpret_cast<uint8_t*>(&t->mem_rsp_tag[0])[k] = q[m][c].front().tag;
                    q[m][c].pop_front();
                }
        t->mem_rsp_valid = rv;
        t->clk = 0; t->eval();
        for (uint32_t v = t->mem_req_valid; v; v &= v - 1) {
            const int k = __builtin_ctz(v), m = k / TB_NCH, c = k % TB_NCH;
            const uint64_t ln = uint64_t(t->mem_req_addr[k]) * TB_NCH + uint64_t(c);
            if (ln * 64 >= SIZE) { fail("memory address beyond 32 GB"); break; }
            Line& L = mem[m].line(ln);
            if (t->mem_req_we >> k & 1) {
                ++writes[m];
                const uint64_t mask = t->mem_req_wmask[2 * k] | uint64_t(t->mem_req_wmask[2 * k + 1]) << 32;
                auto* s = reinterpret_cast<const uint8_t*>(&t->mem_req_wdata[16 * k]);
                auto* d = reinterpret_cast<uint8_t*>(L.data());
                for (int i = 0; i < 64; ++i) if (mask >> i & 1) d[i] = s[i];
            } else {
                ++reads[m];
                q[m][c].push_back({cyc + lat + (jitter ? rng() % (jitter + 1) : 0), reinterpret_cast<const uint8_t*>(&t->mem_req_tag[0])[k], L});
            }
        }
        t->clk = 1; t->eval();
        for (int d = 0; d < 3; ++d) {
            if (t->uart_valid >> d & 1) {
                const char ch = char(t->uart_data >> (8 * d));
                if (ch == '\n') { std::printf("  %s\n", line[d].c_str()); line[d].clear(); } else line[d] += ch;
            }
            if ((t->exit_valid >> d & 1) && !done[d]) {
                done[d] = true;
                const uint32_t code = t->exit_code[d];
                if (code != 0x5555) fail(std::string(NAME[d]) + " program failed, code " + std::to_string(code >> 16));
            }
        }
        for (int s = 0; s < 2; ++s) {
            uint32_t w[3];
            for (int c = 0; c < 3; ++c) w[c] = uint32_t(uint64_t(t->scr_tmds) >> (30 * s + 10 * c)) & 0x3FF;
            scr[s].clock(t->scr_vsync >> s & 1, t->scr_de >> s & 1, w[0], w[1], w[2]);
        }
        if (done[0] && done[1] && !ended) ended = cyc;
        if (ended && cyc > ended + 3 * (W + 16) * (H + 6)) break;   // three more frames
    }
    if (ok && !ended) fail("cycle limit");
    if (ok) {
        for (int s = 0; s < 2; ++s) {
            if (scr[s].frames.size() < 2) { fail("screen " + std::to_string(s) + " showed no complete frames"); continue; }
            int bad = 0;
            for (int i = 0; i < W * H; ++i) bad += scr[s].frames.back()[size_t(i)] != (mem[2 + s].r32(0x90000000ull + 4 * uint64_t(i)) & 0xFFFFFF);
            std::printf("  screen %d: %zu frames, %d of %d pixels differ from memory\n", s, scr[s].frames.size(), bad, W * H);
            if (bad) fail("screen " + std::to_string(s) + " is wrong");
        }
        if (ok) {
            int diff = 0, red = 0, green = 0, back = 0;
            const auto &x = scr[0].frames.back(), &y = scr[1].frames.back();
            for (int i = 0; i < W * H; ++i) { diff += x[size_t(i)] != y[size_t(i)]; red += x[size_t(i)] == 0x3020F0; green += x[size_t(i)] == 0x20E040; back += x[size_t(i)] == x[0]; }
            std::printf("  drawn by two GPUs against one: %d pixels differ (%d red, %d green, %d background)\n", diff, red, green, back);
            if (diff || red < 200 || green < 200 || back < 200) fail("the picture is wrong");
            if (!ppm.empty()) {
                std::FILE* f = std::fopen(ppm.c_str(), "wb");
                std::fprintf(f, "P6\n%d %d\n255\n", W, H);
                for (uint32_t p : x) { const uint8_t c[3] = {uint8_t(p), uint8_t(p >> 8), uint8_t(p >> 16)}; std::fwrite(c, 1, 3, f); }
                std::fclose(f);
            }
        }
        std::printf("  package link: %u requests from package 2, %u from package 1\n", t->x_req_21, t->x_req_12);
        std::printf("  memory reads/writes:");
        const char* const mn[NMEM] = {"omni0", "omni1", "gfx0", "gfx1", "arch"};
        for (int m = 0; m < NMEM; ++m) std::printf(" %s %llu/%llu", mn[m], (unsigned long long)reads[m], (unsigned long long)writes[m]);
        std::printf("\n");
    }
    std::printf("two packages, memory delay %llu-%llu: %s after %llu cycles\n", (unsigned long long)lat, (unsigned long long)(lat + jitter),
                ok ? "PASS" : "FAIL", (unsigned long long)cyc);
    return ok ? 0 : 1;
}
