// All eight dies: package 2 (rtl/pkg2/package2.sv) and bcroner/BriansBonerCores'
// package 1 (rtl/pkg/bonercores_pkg.sv), each simulated from its own
// repository, joined by the package-to-package link here.
//
//   Veight cpu.elf agi.elf omni0.elf omni1.elf [+lat=N] [+jitter=N] [+pkglat=N] [+ppm=FILE] [+maxcycles=N]
//          [+quiet]
//
// Passes when the CPU die's and both BriansOmnibus dies' programs pass, the two
// decoded screens show exactly what is in memory and equal each other, and
// their bottom rows are the pixels the CPU die sent.
//
// +quiet switches the AGI, Supercompute and BriansArch dies off and checks screen
// 0 alone, which then shows a frame made by the CPU die.
#include "Vbonercores_pkg.h"
#include "Vpackage2.h"
#include "verilated.h"
#include "../sw/pkg8/eight.h"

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

using Line = std::array<uint32_t, 16>;
static constexpr uint64_t BASE = 0x80000000ull;
static constexpr unsigned NCH = 4, CAW = 27;                       // 32 GB over 4 channels
static constexpr int W = FRAME_W, H = FRAME_H;
enum { CPU, AGI, OMNI0, OMNI1, GFX0, GFX1, NMEM };
static const char* const NAME[NMEM] = {"cpu", "agi", "omni0", "omni1", "gfx0", "gfx1"};

static uint64_t bits(const uint32_t* w, unsigned lo, unsigned n) {
    uint64_t v = 0;
    for (unsigned i = 0; i < n; ++i) v |= uint64_t(w[(lo + i) / 32] >> ((lo + i) % 32) & 1u) << i;
    return v;
}

struct Memory {
    struct Rd { uint64_t due; uint32_t tag; Line d; };
    std::unordered_map<uint64_t, Line> lines;
    std::deque<Rd> q[NCH];
    uint64_t reads = 0, writes = 0;

    bool load(const std::string& path) {
        std::ifstream f(path, std::ios::binary);
        std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        if (b.size() < 64 || std::memcmp(b.data(), "\177ELF\2", 5) != 0) return false;
        auto rd = [&](size_t o, unsigned n) { uint64_t v = 0; std::memcpy(&v, &b.at(o), n); return v; };
        const uint64_t ph = rd(0x20, 8);
        for (unsigned i = 0; i < rd(0x38, 2); ++i) {
            const size_t p = size_t(ph) + 56 * i;
            if (rd(p, 4) != 1) continue;
            for (uint64_t k = 0, off = rd(p + 8, 8), pa = rd(p + 24, 8), n = rd(p + 32, 8); k < n; ++k)
                reinterpret_cast<uint8_t*>(lines[(pa + k - BASE) >> 6].data())[(pa + k) & 63] = b.at(size_t(off + k));
        }
        return true;
    }
    uint32_t r32(uint64_t a) { return lines[(a - BASE) >> 6][(a & 63) / 4]; }
    // the answers due now, for the 4 channels whose data starts at rdata
    uint32_t answer(uint64_t cyc, uint32_t* rdata, uint32_t (&tag)[NCH]) {
        uint32_t v = 0;
        for (unsigned c = 0; c < NCH; ++c)
            if (!q[c].empty() && q[c].front().due <= cyc) {
                v |= 1u << c;
                std::memcpy(rdata + 16 * c, q[c].front().d.data(), 64);
                tag[c] = q[c].front().tag;
                q[c].pop_front();
            }
        return v;
    }
    void take(unsigned c, bool we, uint64_t addr, const uint32_t* data, const uint32_t* mask, uint32_t tag, uint64_t due) {
        Line& L = lines[addr * NCH + c];
        if (we) {
            ++writes;
            for (int i = 0; i < 64; ++i)
                if (mask[i / 32] >> (i % 32) & 1) reinterpret_cast<uint8_t*>(L.data())[i] = reinterpret_cast<const uint8_t*>(data)[i];
        } else { ++reads; q[c].push_back({due, tag, L}); }
    }
};

template <class T> struct Wire {                                   // one direction of the package link
    std::deque<std::pair<uint64_t, T>> q;
    uint64_t count = 0;
    void send(uint64_t due, bool v, const T& x) { if (v) { q.emplace_back(due, x); ++count; } }
    bool recv(uint64_t cyc, T& x) {
        if (q.empty() || q.front().first > cyc) return false;
        x = q.front().second;
        q.pop_front();
        return true;
    }
};

struct Screen {                                                    // a TMDS receiver
    std::vector<uint32_t> px, last;
    size_t frames = 0;
    int last_vs = 0;
    static uint32_t dec(uint32_t s) {
        const uint32_t q = (s >> 9 & 1) ? ~s & 0xFF : s & 0xFF;
        uint32_t d = q & 1;
        for (int i = 1; i < 8; ++i) d |= (((q >> i ^ q >> (i - 1)) & 1) ^ !(s >> 8 & 1)) << i;
        return d;
    }
    void clock(int vs, int de, uint32_t c0, uint32_t c1, uint32_t c2) {
        if (de) px.push_back(dec(c2) | dec(c1) << 8 | dec(c0) << 16);
        if (vs && !last_vs) { if (px.size() == size_t(W * H)) { last = px; ++frames; } px.clear(); }
        last_vs = vs;
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::vector<std::string> elf;
    std::string ppm;
    uint64_t lat = 60, jitter = 40, pkglat = 20, maxc = 20000000;
    bool quiet = false;
    for (int i = 1; i < argc; ++i) {
        const std::string s = argv[i];
        auto num = [&](const char* k, uint64_t& v) { if (s.rfind(k, 0) == 0) v = std::stoull(s.substr(std::strlen(k))); };
        num("+lat=", lat); num("+jitter=", jitter); num("+pkglat=", pkglat); num("+maxcycles=", maxc);
        if (s.rfind("+ppm=", 0) == 0) ppm = s.substr(5);
        if (s == "+quiet") quiet = true;
        if (s[0] != '+') elf.push_back(s);
    }
    std::array<Memory, NMEM> mem;
    if (elf.size() != 4) { std::printf("usage: %s cpu.elf agi.elf omni0.elf omni1.elf\n", argv[0]); return 2; }
    for (int m = 0; m < 4; ++m) if (!mem[size_t(m)].load(elf[size_t(m)])) { std::printf("cannot load %s\n", elf[size_t(m)].c_str()); return 2; }

    auto a = std::make_unique<Vbonercores_pkg>();
    auto b = std::make_unique<Vpackage2>();
    using Req = std::decay_t<decltype(b->x_tx_req)>;
    using Rsp = std::decay_t<decltype(b->x_tx_rsp)>;
    static_assert(sizeof(a->x_tx_req) == sizeof(Req) && sizeof(a->x_tx_rsp) == sizeof(Rsp), "the packages' link formats differ");
    Wire<Req> q21, q12;
    Wire<Rsp> s21, s12;
    std::mt19937 rng(11);
    std::string text[4];
    static const char* const WHO[4] = {"cpu   ", "agi   ", "omni0 ", "omni1 "};
    Screen scr[2];
    uint64_t cyc = 0, ended = 0;
    bool done[3] = {}, ok = true;                                  // CPU die, BriansOmnibus 0 and 1
    auto fail = [&](const std::string& why) { std::printf("FAIL: %s (cycle %llu)\n", why.c_str(), (unsigned long long)cyc); ok = false; };
    auto put = [&](int d, char ch) {
        if (ch == '\n') { std::printf("%s| %s\n", WHO[d], text[d].c_str()); std::fflush(stdout); text[d].clear(); } else text[d] += ch;
    };
    auto exited = [&](int d, uint32_t code, uint32_t good) {
        if (done[d]) return;
        done[d] = true;
        if (code != good) fail(std::string(d ? (d == 1 ? "BriansOmnibus 0" : "BriansOmnibus 1") : "CPU die") + "'s program failed, code " + std::to_string(d ? code >> 16 : code));
    };

    a->cpu_req_ready = a->agi_req_ready = (1u << NCH) - 1;
    b->mem_req_ready = 0xFFFF;
    a->x_up = 1;
    a->die_on = quiet ? 1 : 0xF;
    a->rst_n = b->rst_n = 0;
    for (int i = 0; i < 8; ++i) { a->clk = b->clk = i & 1; a->eval(); b->eval(); }
    a->clk = b->clk = 0;
    a->rst_n = b->rst_n = 1;
    for (; cyc < maxc && ok; ++cyc) {
        uint32_t tag[NCH] = {}, v = 0;
        auto pack = [&](unsigned tw) { uint32_t t = 0; for (unsigned c = 0; c < NCH; ++c) t |= tag[c] << (c * tw); return t; };
        a->cpu_rsp_valid = mem[CPU].answer(cyc, &a->cpu_rsp_rdata[0], tag); a->cpu_rsp_tag = pack(2);
        a->agi_rsp_valid = mem[AGI].answer(cyc, &a->agi_rsp_rdata[0], tag); a->agi_rsp_tag = pack(3);
        uint32_t ct = 0, gt = 0;
        for (unsigned m = 0; m < 4; ++m) {
            v |= mem[OMNI0 + m].answer(cyc, &b->mem_rsp_rdata[64 * m], tag) << (4 * m);
            if (m < 2) ct |= pack(1) << (4 * m); else gt |= pack(4) << (16 * (m - 2));
        }
        b->mem_rsp_valid = v; b->cpu_rsp_tag = ct; b->gpu_rsp_tag = gt;
        a->x_rx_req_valid = q21.recv(cyc, a->x_rx_req);
        a->x_rx_rsp_valid = s21.recv(cyc, a->x_rx_rsp);
        b->x_rx_req_valid = q12.recv(cyc, b->x_rx_req);
        b->x_rx_rsp_valid = s12.recv(cyc, b->x_rx_rsp);
        a->clk = b->clk = 0;
        a->eval(); b->eval();

        q21.send(cyc + pkglat, b->x_tx_req_valid, b->x_tx_req);
        s21.send(cyc + pkglat, b->x_tx_rsp_valid, b->x_tx_rsp);
        q12.send(cyc + pkglat, a->x_tx_req_valid, a->x_tx_req);
        s12.send(cyc + pkglat, a->x_tx_rsp_valid, a->x_tx_rsp);
        auto due = [&] { return cyc + lat + (jitter ? rng() % (jitter + 1) : 0); };
        for (unsigned c = 0; c < NCH; ++c) {
            if (a->cpu_req_valid >> c & 1)
                mem[CPU].take(c, a->cpu_req_we >> c & 1, bits(&a->cpu_req_addr[0], c * CAW, CAW), &a->cpu_req_wdata[16 * c], &a->cpu_req_wmask[2 * c], a->cpu_req_tag >> (2 * c) & 3, due());
            if (a->agi_req_valid >> c & 1)
                mem[AGI].take(c, a->agi_req_we >> c & 1, bits(&a->agi_req_addr[0], c * CAW, CAW), &a->agi_req_wdata[16 * c], &a->agi_req_wmask[2 * c], a->agi_req_tag >> (3 * c) & 7, due());
        }
        for (uint32_t r = b->mem_req_valid; r; r &= r - 1) {
            const unsigned k = unsigned(__builtin_ctz(r)), m = k / NCH, c = k % NCH;
            const uint32_t t = m < 2 ? uint32_t(b->cpu_req_tag) >> k & 1 : uint32_t(b->gpu_req_tag) >> (4 * (k - 8)) & 15;
            mem[OMNI0 + m].take(c, b->mem_req_we >> k & 1, bits(&b->mem_req_addr[0], k * CAW, CAW), &b->mem_req_wdata[16 * k], &b->mem_req_wmask[2 * k], t, due());
        }
        a->clk = b->clk = 1;
        a->eval(); b->eval();

        if (a->cpu_tx_valid) put(0, char(a->cpu_tx_data));
        if (a->agi_tx_valid) put(1, char(a->agi_tx_data));
        if (a->exit_valid) exited(0, uint32_t(a->exit_code), 0);
        for (int d = 0; d < 2; ++d) {
            if (b->uart_tx_valid >> d & 1) put(2 + d, char(b->uart_tx_data >> (8 * d)));
            if (b->exit_valid >> d & 1) exited(1 + d, uint32_t(uint64_t(b->exit_code) >> (32 * d)), 0x5555);
            uint32_t w[3];
            for (int c = 0; c < 3; ++c) w[c] = uint32_t(uint64_t(b->scr_tmds) >> (30 * d + 10 * c)) & 0x3FF;
            scr[d].clock(b->scr_vsync >> d & 1, b->scr_de >> d & 1, w[0], w[1], w[2]);
        }
        if (done[0] && done[1] && done[2] && !ended) ended = cyc;
        if (ended && cyc > ended + 100) break;
    }
    if (ok && !ended) fail("cycle limit");
    if (ok && quiet) {
        int wrong = 0, other = 0;
        for (int i = 0; i < W * H && scr[0].frames; ++i) {
            wrong += scr[0].last[size_t(i)] != (mem[GFX0].r32(FRAME + 4 * uint64_t(i)) & 0xFFFFFF);
            other += scr[0].last[size_t(i)] != (BAND_PIXEL(i) & 0xFFFFFF);
        }
        std::printf("screen 0: %zu frames; pixels unlike memory %d, unlike the CPU die's frame %d\n", scr[0].frames, wrong, other);
        if (scr[0].frames < 2 || wrong || other) fail("the picture is wrong");
        if (mem[AGI].reads || mem[AGI].writes) fail("the AGI die is off but used its memory");
    } else if (ok) {
        int wrong = 0, diff = 0, band = 0, red = 0, green = 0;
        for (int s = 0; s < 2; ++s) {
            if (scr[s].frames < 2) { fail("screen " + std::to_string(s) + " showed no complete frames"); return 1; }
            for (int i = 0; i < W * H; ++i) wrong += scr[s].last[size_t(i)] != (mem[size_t(GFX0 + s)].r32(FRAME + 4 * uint64_t(i)) & 0xFFFFFF);
            for (int i = 0; i < W * BAND_ROWS; ++i) band += scr[s].last[size_t(W * (H - BAND_ROWS) + i)] != (BAND_PIXEL(i) & 0xFFFFFF);
        }
        for (int i = 0; i < W * H; ++i) {
            diff += scr[0].last[size_t(i)] != scr[1].last[size_t(i)];
            red += scr[0].last[size_t(i)] == 0x3020F0;
            green += scr[0].last[size_t(i)] == 0x20E040;
        }
        std::printf("screens: %zu and %zu frames; pixels unlike memory %d, unlike each other %d, unlike the CPU die's band %d\n",
                    scr[0].frames, scr[1].frames, wrong, diff, band);
        if (wrong || diff || band || red < 200 || green < 200) fail("the picture is wrong");
        if (!ppm.empty()) {
            std::FILE* f = std::fopen(ppm.c_str(), "wb");
            std::fprintf(f, "P6\n%d %d\n255\n", W, H);
            for (uint32_t p : scr[0].last) { const uint8_t c[3] = {uint8_t(p), uint8_t(p >> 8), uint8_t(p >> 16)}; std::fwrite(c, 1, 3, f); }
            std::fclose(f);
        }
    }
    std::printf("package link: %llu requests from package 2, %llu from package 1\nmemory reads/writes:",
                (unsigned long long)q21.count, (unsigned long long)q12.count);
    for (int m = 0; m < NMEM; ++m) std::printf(" %s %llu/%llu", NAME[m], (unsigned long long)mem[size_t(m)].reads, (unsigned long long)mem[size_t(m)].writes);
    std::printf(quiet ? "\nCPU die and package 2 alone, memory" : "\neight dies, memory"); std::printf(" %llu-%llu cycles, package link %llu: %s after %llu cycles\n", (unsigned long long)lat,
                (unsigned long long)(lat + jitter), (unsigned long long)pkglat, ok ? "PASS" : "FAIL", (unsigned long long)cyc);
    return ok ? 0 : 1;
}
