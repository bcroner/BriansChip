// The PCIe endpoint on its own (rtl/chip/pcie_ep.sv): this chip as a device of
// a BriansSupercompute board. The testbench is the other package's root
// complex on one side (one doubleword at a time, the request held until ready,
// as rtl/die/pcie_link.sv drives it there) and this chip's fabric and software
// on the other.
#include "Vpcie_ep.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <map>

namespace {
Vpcie_ep* t;
uint64_t cyc = 0;
std::map<uint64_t, uint64_t> mem;       // this chip's memory, behind the fabric
uint64_t fabric_reads = 0, fabric_writes = 0;
int gnt_delay = 0;

void tick() {
    // the fabric: grant after a few cycles, like a real HBM queue
    bool gnt = false;
    if (t->m_req_o) {
        if (gnt_delay > 0) gnt_delay--;
        else gnt = true;
    } else gnt_delay = 3;
    t->m_gnt_i = gnt;
    if (gnt) {
        if (t->m_we_o) { mem[t->m_addr_o] = t->m_wdata_o; fabric_writes++; }
        else { t->m_rdata_i = mem.count(t->m_addr_o) ? mem[t->m_addr_o] : 0; fabric_reads++; }
    }
    t->clk = 0; t->eval();
    t->clk = 1; t->eval();
    cyc++;
}

// the root complex's side of the link
uint64_t link(bool we, uint32_t addr, uint64_t wdata = 0) {
    t->lnk_req_i = 1; t->lnk_we_i = we; t->lnk_addr_i = addr;
    t->lnk_wdata_i = wdata; t->lnk_wmask_i = 0xFF;
    t->eval();
    for (int i = 0; !t->lnk_ready_o; i++) {
        tick(); t->eval();
        if (i > 1000) { std::printf("FAIL: the endpoint never answered 0x%x\n", addr); std::exit(1); }
    }
    uint64_t r = t->lnk_rdata_o;
    tick();
    t->lnk_req_i = 0; t->lnk_we_i = 0;
    tick();
    return r;
}

// this chip's own software, through the MMIO registers
uint64_t chip_read(uint8_t off) {
    t->io_req_i = 1; t->io_we_i = 0; t->io_addr_i = off;
    t->eval();
    uint64_t r = t->io_rdata_o;
    tick();
    t->io_req_i = 0;
    return r;
}
void chip_write(uint8_t off, uint64_t v) {
    t->io_req_i = 1; t->io_we_i = 1; t->io_addr_i = off; t->io_wdata_i = v;
    tick();
    t->io_req_i = 0; t->io_we_i = 0;
    tick();
}

constexpr uint32_t BAR_BYTES = 0x1000000;     // the parameter this testbench builds with
constexpr uint64_t BAR_BASE  = 0x80000000;
constexpr uint8_t  EP_HOST_MBOX = 0x00, EP_MBOX = 0x08, EP_STATUS = 0x10, EP_COUNT = 0x18;
}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    t = new Vpcie_ep;
    t->rst_n = 0;
    t->lnk_req_i = 0; t->lnk_we_i = 0; t->lnk_addr_i = 0; t->lnk_wdata_i = 0; t->lnk_wmask_i = 0;
    t->lnk_up_i = 0; t->m_gnt_i = 0; t->m_rdata_i = 0;
    t->io_req_i = 0; t->io_we_i = 0; t->io_addr_i = 0; t->io_wdata_i = 0;
    for (int i = 0; i < 4; i++) tick();
    t->rst_n = 1;
    t->lnk_up_i = 1;
    for (int i = 0; i < 4; i++) tick();

    // 1. the host writes this chip's memory through the BAR, and reads it back
    const int N = 32;
    for (int i = 0; i < N; i++) link(true, 0x1000 + 8 * i, 0xC0DE0000ull + uint64_t(i));
    for (int i = 0; i < N; i++) {
        uint64_t v = link(false, 0x1000 + 8 * i);
        if (v != 0xC0DE0000ull + uint64_t(i)) {
            std::printf("FAIL: the host read 0x%llx at BAR 0x%x\n", (unsigned long long)v, 0x1000 + 8 * i);
            return 1;
        }
    }
    // it landed in this chip's memory at BAR_BASE
    for (int i = 0; i < N; i++) {
        uint64_t a = BAR_BASE + 0x1000 + 8 * uint64_t(i);
        if (!mem.count(a) || mem[a] != 0xC0DE0000ull + uint64_t(i)) {
            std::printf("FAIL: this chip's memory at 0x%llx holds 0x%llx\n", (unsigned long long)a,
                        (unsigned long long)(mem.count(a) ? mem[a] : 0));
            return 1;
        }
    }

    // 2. what this chip's software writes, the host reads through the BAR
    mem[BAR_BASE + 0x2000] = 0x5EED5EED5EED5EEDull;
    if (link(false, 0x2000) != 0x5EED5EED5EED5EEDull) {
        std::printf("FAIL: the host did not see what this chip wrote\n");
        return 1;
    }

    // 3. the mailbox: the host's word raises the interrupt, this chip answers
    if (t->irq_o) { std::printf("FAIL: interrupt before any host word\n"); return 1; }
    link(true, BAR_BYTES + EP_HOST_MBOX, 0xABCD);
    if (!t->irq_o) { std::printf("FAIL: no interrupt after the host's mailbox write\n"); return 1; }
    if (chip_read(EP_HOST_MBOX) != 0xABCD) { std::printf("FAIL: this chip did not see 0xABCD\n"); return 1; }
    if (!(chip_read(EP_STATUS) & 1)) { std::printf("FAIL: status does not show a word waiting\n"); return 1; }
    if (!(chip_read(EP_STATUS) & 2)) { std::printf("FAIL: status does not show the link up\n"); return 1; }
    if (link(false, BAR_BYTES + EP_STATUS) & 1) {
        std::printf("FAIL: the host thinks this chip has already answered\n");
        return 1;
    }

    chip_write(EP_MBOX, 0xABCE);                        // the answer clears the interrupt
    if (t->irq_o) { std::printf("FAIL: the interrupt stayed up after the answer\n"); return 1; }
    if (link(false, BAR_BYTES + EP_MBOX) != 0xABCE) { std::printf("FAIL: the host did not get 0xABCE\n"); return 1; }
    if (!(link(false, BAR_BYTES + EP_STATUS) & 1)) {
        std::printf("FAIL: the host does not see that this chip answered\n");
        return 1;
    }

    // 4. this chip counts what the host moved through the BAR
    uint64_t count = chip_read(EP_COUNT);
    if (count != uint64_t(2 * N + 1)) {
        std::printf("FAIL: the endpoint counted %llu host accesses, expected %d\n",
                    (unsigned long long)count, 2 * N + 1);
        return 1;
    }

    std::printf("tb-pcie-ep: %d doublewords each way through the BAR (%llu fabric reads, %llu writes), "
                "mailbox both ways, %llu cycles: PASS\n", N, (unsigned long long)fabric_reads,
                (unsigned long long)fabric_writes, (unsigned long long)cyc);
    delete t;
    return 0;
}
