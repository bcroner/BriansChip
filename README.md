# BriansChip

One die with a [BriansRISCV](https://github.com/bcroner/BriansRISCV) CPU
cluster and [BriansArch](https://github.com/bcroner/BriansArch) NAND groups,
with HBM.

| block | at full size |
|---|---|
| CPU | 4 BriansRISCV cores: 10-wide out-of-order RV64GC (IMAFDC) with M/S/U modes, Sv39 MMU and PMP, 640-entry ROB, TAGE; 32 KB L1I and 8 KB L1D each |
| GPU | 256 BriansArch groups x 256 hierarchical units x 256 NAND gates = **16.8 million NAND gates**, 12 exports per cluster; each group has its own clock gate and reset |
| GPU controller | per-group windows, 16 DMA channels (4 lanes each), done interrupts to the harts |
| memory | 4 HBM3 stacks, 128 pseudo-channel ports, 64 GB, interleaved by 64-byte line |
| 3SAT accelerator | [BriansBonerCores](https://github.com/bcroner/BriansBonerCores) block for [getfactors](https://github.com/bcroner/getfactors): 4 small RV cores with 3SAT/2SAT instructions (loaded and started by the CPU), a 2-SAT edge DMA, a 512-bit 4,096-variable HBM clause streamer, and a hardware search engine (4,096-level decision stack, backtracking, UNSAT detection) |
| PCIe endpoint | this chip as a device of a [BriansSupercompute](https://github.com/bcroner/BriansSupercompute) board (its spec section 9): the host reads and writes this chip's memory through the endpoint's BAR as a fabric master, and the two share a mailbox, with the host's word raising an interrupt here (`pcie_ep.sv`, registers at `0x2100_0000`, PLIC source 3) |
| devices | boot ROM, CLINT timer, PLIC, 16550 UART, test status |
| size | about 71 billion transistors; one reticle-limited die ([docs/ESTIMATES.md](docs/ESTIMATES.md)) |

Everything in `rtl/` is synthesizable SystemVerilog. The HBM controller and
PHY are the target process's IP; the chip connects to them through one port
per pseudo-channel.

## Block diagram

```mermaid
flowchart LR
    subgraph CPU["CPU cluster (cpu_cluster.sv)"]
        C0["core 0<br/>L1I + L1D"]
        C1["core 1<br/>L1I + L1D"]
        C2["core 2<br/>L1I + L1D"]
        C3["core 3<br/>L1I + L1D"]
    end
    subgraph GPU["256 BriansArch groups"]
        G0["group 0<br/>256 units"]
        G1["group 1"]
        GN["... group 255"]
    end
    CTRL["GPU controller<br/>windows, 16 DMA channels,<br/>clock gates, interrupts"]
    FAB["chip fabric<br/>(chip_fabric.sv)"]
    HBM["128 HBM pseudo-channel ports<br/>(to HBM controller + PHY IP)"]
    IO["boot ROM, CLINT,<br/>UART, test status"]
    CPU -- "1 port, snoops,<br/>line invalidations" --> FAB
    CTRL -- "64 DMA lanes" --> FAB
    FAB --> HBM
    FAB -- MMIO --> IO
    IO -- "GPU registers<br/>and windows" --> CTRL
    CTRL -- "config / read buses,<br/>clock enables, resets" --> GPU
    CTRL -- "MEIP" --> CPU
```

## How it works

**Boot.** Every hart starts in the boot ROM at `0x1000`, which jumps to the
start of HBM (`0x8000_0000`). Software there was put in HBM by the boot flow
(the testbench preloads it).

**CPU on a real memory system.** BriansRISCV's cluster read an ideal memory
in the same cycle. Here each core has an instruction cache (`l1i_cache.sv`);
the fetch stage waits while it misses and ends a bundle where a cache line
ends. A second lookup port supplies the upper half of a 32-bit instruction
that continues into the next line or page (compressed code makes these
common). The data cache keeps each bus transaction until memory answers, even if
the core squashes the load, and drops a refill that a newer write touched.
Stores from any core are broadcast to all caches; lines written by DMA arrive
as invalidations. Atomics (A extension) are performed by the cluster: it
holds the fabric port, reads the doubleword, and writes the new value back,
so no other hart's access comes between; LR/SC reservations are per 64-byte
line and are cleared by other harts' writes and by DMA invalidations. The
cores read the CLINT's `mtime` as their `time` CSR. The CPU passes the
official riscv-tests with HBM latencies from 1 to 300 cycles.

The core is kept in step with [BriansRISCV](https://github.com/bcroner/BriansRISCV),
which boots OpenSBI and Linux (SMP on 4 harts); `rtl/cpu` holds a
copy of its core files but for one change, plus this chip's own L1I, L1D, tile
and cluster. The change is in `rob_640.sv`: an interrupt waits while the oldest
instruction's memory access is in flight. BriansRISCV's memory answers in the
same cycle, so it never needed this; here an interrupted atomic was performed
twice.

**Fabric.** The CPU port and every DMA lane is a master with one transaction
in flight, so 65 masters keep up to 65 requests in flight. HBM writes are
posted; reads answer when the pseudo-channel returns the line. Each
pseudo-channel answers in order, so a read sees an earlier write to its line.

**GPU groups.** The CPU sees each group through a window: 32-bit word `a` of
group `g` (the group's own configuration and read addresses, see
`rtl/gpu/nand_group.sv`) is at `0x100_0000_0000 + (g << 30) + 4a`. Groups
start with their clocks off and held in reset. A DMA channel streams a
compiled program (the `(address, data)` pairs from the BriansArch group
compiler) from HBM into a group, one word per cycle with 4 lines in flight,
and copies results back. Each group's `done` raises an interrupt.

## Memory map

| address | what |
|---|---|
| `0x0000_1000` | boot ROM (4 KB) |
| `0x0010_0000` | test status (simulation, bring-up): `0x5555` pass, `(code << 16) \| 0x3333` fail |
| `0x0200_0000` | CLINT: `msip` (+4 per hart), `mtimecmp` at `+0x4000` (+8 per hart), `mtime` at `+0xBFF8` |
| `0x0C00_0000` | PLIC (SiFive map; contexts 2h = hart h M mode, 2h+1 = S mode). Source 1: UART, source 2: GPU, source 3: PCIe endpoint |
| `0x1000_0000` | UART: 16550A, byte registers at offsets 0-7 |
| `0x2000_0000` | GPU controller registers (below) |
| `0x2100_0000` | PCIe endpoint (below) |
| `0x3000_2000` | BriansBonerCores 3SAT accelerator, 32-bit registers (below) |
| `0x8000_0000` | HBM, 64 GB (cacheable) |
| `0x100_0000_0000` | GPU group windows, 1 GB per group |

GPU controller (`rtl/chip/gpu_ctrl.sv`, C names in `sw/brc.h`):

| offset | register |
|---|---|
| `0x000` | INFO: groups, DMA channels, lanes, units per group |
| `0x008` | PID used by CPU writes through the windows |
| `0x100 + 8k` | CLK_EN for groups 64k..64k+63 (0 at reset) |
| `0x200 + 8k` | RESET, 1 = held in reset (all 1 at reset) |
| `0x300 + 8k` | DONE (read) |
| `0x400 + 8k` / `0x500 + 8k` | IRQ_EN / IRQ_PEND (write 1 to clear) |
| `0x600` | HART_IRQ: harts that receive the GPU interrupt directly as MEIP (bare metal; under an OS, use PLIC source 2) |
| `0x608` / `0x610` | DMA_IRQ_EN / DMA_IRQ_PEND |
| `0x1000 + 0x40c` | DMA channel c: SRC, DST, COUNT, GROUP, PID, RD_ADDR, RUN, STRIDE |
| `0x1800 + 8c` | DMA channel c CTRL: write 1 load, 3 readback; read bit 0 busy, bit 1 done |

BriansBonerCores accelerator (`rtl/boner/`, C names and helpers in
`sw/boner_mmio.h`). Every register is 32 bits; use 32-bit loads and stores.

| offset | register |
|---|---|
| `0x00` | CTRL: bit 0 enables the block (0 holds it in reset), bits 11:8 scheduler interrupts to the 4 cores |
| `0x04` | STATUS: cores halted (bits 3:0), snoop seen (bit 4, write 1 to clear) |
| `0x10`-`0x1C` / `0x20`-`0x2C` | x10 of cores 0-3, low / high words |
| `0x40` | MEM_ADDR: word index (bits 7:0), data memory (bit 8; 0 = instruction memory), core (bits 13:12) |
| `0x44` | MEM_DATA: write a 32-bit word at MEM_ADDR; the index then advances |
| `0x48` | RUN: bits 3:0 start cores (0 holds a core at pc 0 and clears its halt); read: bits 7:4 halted |
| `0x50`-`0x64` | 2-SAT edge DMA: BASE, CFG (count, destination vector register, core mask), CTRL (1 = start), STATUS (bit 0 busy, bit 1 done, bits 31:16 edges streamed), IDX / DATA (edge table, 256 words) |
| `0x70`-`0x7C` | HBM clause streamer on HBM channel NCH-1: ADDR (channel line), BEATS, CTRL (1 = start), STATUS (bit 0 busy, bit 1 done, bit 2 contradiction, bits 31:16 beats) |
| `0x80`-`0x9C` | CDCL engine: CFG (variables, beats), BASE_ADDR (first clause line; bit 31: from HBM channel NCH-1 instead of the table), CTRL (1 = solve, 0 = stop, also mid-search, and clear the result bits), STATUS (bit 0 busy, bit 1 SAT, bit 2 UNSAT, bit 3 aborted: decision stack full), DECISIONS, CONFLICTS, CLAUSE_IDX / CLAUSE_DATA (clause table: 64 lines of 16 packed 12-bit-variable edges) |
| `0xA0` | streamer variables: write `var \| 1<<16` (true) `\| 1<<17` (false) to set one, `1<<31` to clear all; read: NCH (HBM pseudo-channels) |
| `0xA4` | streamer probe: write a variable; read bit 0 true, bit 1 false |

`sw/boner_demo.c` (the steps are in `sw/boner_test.c`):

1. streams 2-SAT edges into the cores' vector registers by DMA;
2. loads a program into each of the four cores (`MEM_ADDR`/`MEM_DATA`),
   starts them (`RUN`), and reads each core's x10: the cores test four
   assignments of an 8-clause 3-SAT formula with `SAT3_V8`, three taking the
   clauses from DMA and one from its own data memory with `VLOAD`;
3. writes a chain of implications to HBM, sets x2 true (`0xA0`), streams
   it, and probes that x3, x4 became true and x5 false (`0xA4`); a second
   pass with x5 also true reports the contradiction;
4. has the search engine prove one formula SAT (after a conflict and a
   backtrack) and one UNSAT (two conflicts, decision stack exhausted).

`sw/boner_selftest.c` is a shorter check of the DMA and the search engine.
`sw/boner_stress.c` covers the hard cases: searches over 40 and 81 variables,
stopping a search midway, resetting the block with reads in flight, core
interrupts, and passes from HBM while three harts and two GPU DMA channels use
the same channel.

The streamer and the search engine read HBM channel NCH-1 through
`rtl/chip/hbm_share.sv`, which shares it with the fabric and routes each
answer by its tag, so they can run while everything else does. Software only
has to read back the clause lines it wrote before starting them (stores are
posted). ADDR, BEATS, CFG and BASE_ADDR do not change while their unit is busy.

The search engine takes its clauses from its own 64-line table, or from HBM (up
to 4,095 lines). They are two-literal implications. CFG's variable count must be the
highest variable any of them uses. The engine keeps each decision and
backtracks to the most recent one it has not flipped; it does not learn
clauses, so hard formulas can take exponential time.


## PCIe endpoint

This chip as a device of a [BriansSupercompute](https://github.com/bcroner/BriansSupercompute)
board, whose spec (section 9) makes BriansSupercompute the board's boot master
and this package a PCIe endpoint on a Gen6 x16 link. `rtl/chip/pcie_ep.sv` has
two sides:

* **The link**, driven by the other package's root complex one doubleword at a
  time, the request held until the endpoint answers. Addresses below the BAR
  size are the BAR, a window on this chip's memory at `RAM_BASE`, which the
  endpoint reaches as a fabric master (port 1) -- so the host reads and writes
  this chip's HBM. The 256 bytes above the BAR are the endpoint's own
  registers: `HOST_MBOX`, `EP_MBOX` and a status bit saying whether this chip
  has answered.
* **This chip's software**, through the registers at `0x2100_0000`:

| offset | register |
|---|---|
| `0x00` | `HOST_MBOX`: the word the host left (read only here) |
| `0x08` | `EP_MBOX`: this chip's answer; writing it clears the interrupt |
| `0x10` | `STATUS`: bit 0 a host word is waiting, bit 1 the link is up, bit 2 a link access is in flight |
| `0x18` | `COUNT`: doublewords the host has moved through the BAR |

A host write to `HOST_MBOX` raises PLIC source 3, so the harts need not poll.
`make pcie-ep-test` drives the link the way the root complex does and checks
both directions through the BAR, the mailbox both ways, the interrupt and the
count.

**Against the real host.** The endpoint is also run against BriansSupercompute's
own RTL, not only a testbench playing its part: that repo's `make board-test`
verilates its host cluster and root complex and this chip separately, each from
its own repository, and joins them at the link's pins. `make board-lib` here
builds this chip as the library that testbench links, and `sw/pcie_board.c`
(`make pcie-board-sw`) is the program this chip's harts run there: it takes the
endpoint's interrupt through the PLIC and answers the host's mailbox words --
read a doubleword of this chip's memory as its CPU sees it, store one for the
host to read back through the BAR, report the interrupt and BAR-access counts.
Over there the host writes this chip's memory and this chip's CPU reads it,
and the reverse; a line this chip has cached reads new after the host rewrites
it (the endpoint is a fabric master like the DMA lanes, so its writes
invalidate the harts' caches -- the board test fails on a chip where they do
not); and the host's DMA engine moves a block from this chip's memory into its
own HBM and back. The host's Linux driver runs against it unchanged
(`make board-linux` there).

## Running a GPU program from the CPU

`sw/gpu_demo.c`, in order:

1. `CLK_EN` and `RESET` turn the groups on.
2. A window write to the group's pid register (`0x01FF00`) claims each group.
3. One DMA channel per group loads its configuration (all at once).
4. A window write to `0x01FF01` starts each group; the CPU waits for `DONE`,
   and checks that the done interrupt is pending and visible as MEIP in `mip`.
5. DMA readback copies every gate's result to HBM (8 words per unit, one unit
   every `0x10000`), and the CPU checks the results.

## Build and test

Needs Verilator 5 (5.020, Ubuntu's, or newer), a RISC-V compiler (Ubuntu:
`gcc-riscv64-unknown-elf`; Homebrew: `riscv64-elf-gcc`), and git.

```
make lint        # whole chip, all warnings (small configuration)
make lint-full   # chip-level logic at full size: 256 groups, 128 HBM channels, 16 DMA channels
make build       # simulator: 4 full cores, 2 groups of 32 units, 4 HBM channels, 2 DMA channels
make sw          # hello (4 harts), smp_demo, irq_test (UART interrupt through the PLIC to M and S mode), irq_atomic (atomics and a ticket lock under timer interrupts), boner_demo, boner_selftest, boner_stress, gpu_demo
make isa         # official riscv-tests: rv64ui um ua uc uf ud mi si (133 programs)
make isa-vm      # the Sv39 virtual-memory riscv-tests: ui um ua uc uf ud (110 programs; slow)
make test        # lint, build, sw, isa
```

`obj_dir/Vbrians_chip +elf=prog.elf [+gpu] [+hbmlat=N] [+verbose]`
runs a program; `+gpu` compiles a 64-bit adder for each group and leaves the
job table `sw/gpu_demo.c` reads at `0x9000_0000`.

**Linux.** The chip has the same memory map as BriansRISCV's cluster (CLINT,
PLIC, 16550 UART, RAM at `0x8000_0000`), so the OpenSBI + Linux image that
BriansRISCV's `HARTS=4 sw/linux/build.sh` builds runs here. A copy, with the
clock declared as 100 MHz, is in `sw/linux/`. One command boots it to a BusyBox shell, types a few
commands and checks that the shell counts 4 processors:

```
make linux                    # start, or go on from the last checkpoint
sw/linux/boot.sh --status     # how far it is, from another terminal
```

It takes hours. The boot passes after 1,401,638,335 cycles (BriansRISCV, with
ideal memory, needs 65 million): an 8 KB L1D, no L2 and 100-cycle HBM make
this chip slow, and the 8250 serial driver's probe alone waits about 800
million cycles. An Apple M5 simulates 17,000 to 30,000 cycles per second. Every
20 million cycles the whole machine is saved to `linux-run/`; Ctrl-C saves too,
and the same command goes on from there, cycle for cycle.

`make linux` uses its own simulator (`make boot-sim`: the same chip with 4 units
per GPU group). In it `+save=FILE [+save_every=N]` and `+restore=FILE` work with
any program; the options are listed in `tb/tb_chip.cpp`.
`+bin` loads a raw image, `+input` types into the UART once `+input_after`
has appeared, `+exit_on` ends the run when the console prints TEXT, and
`+stall=0` turns off the no-progress check (an idle kernel waits in WFI).

Results (`+hbmlat=100`):

| test | result |
|---|---|
| riscv-tests rv64ui, um, ua, uc, uf, ud, mi, si (133 programs) | all pass |
| Sv39 riscv-tests ui, um, ua, uc, uf, ud (110 programs) | all pass |
| hello and smp_demo on 4 harts; irq_test; irq_atomic | pass |
| boner_demo: 2-SAT edge DMA, 4 cores loaded and run from the CPU, HBM clause stream propagation and contradiction, CDCL SAT and UNSAT | pass |
| boner_selftest; boner_stress (`+hbmlat=` 1, 7, 100, 300) | pass |
| gpu_demo: 2 groups, each a 64-bit adder of 2,887 gates (12,372 configuration words by DMA) | both sums correct; window read matches the DMA copy; done interrupt and MEIP seen |

Lint: `make lint` (everything, small) and `make lint-full` (all chip-level
logic at full size, each group a black box) are clean with `-Wall`. The full
256-unit group lints clean in BriansArch; elaborating all 256 groups at once
needs more memory than a 16 GB machine has (they are 99.6% of the chip).

## Sources

The CPU is BriansRISCV's core (`rtl/cpu/`, kept in step with it; the caches,
tile and cluster are this chip's own), and `rtl/chip/plic.sv` and
`rtl/chip/uart16550.sv` are BriansRISCV's; the
groups and their compiler are BriansArch at 4df736b (`rtl/gpu/`, `sim/`).

## What a tape-out still needs

* The HBM controller and PHY IP, the silicon interposer and package (CoWoS
  class), and the I/O ring.
* A PLL and clock tree; reset and test pads; JTAG/debug; scan (DFT).
* SRAM macros from the memory compiler for the caches, register file, ROB,
  queues and the groups' configuration storage (written as flip-flops here).
* A UART serializer at the pad (the chip outputs transmit bytes).
* Power domains with isolation, if idle groups should be powered off rather
  than clock-gated and held in reset.
* Timing: the groups' and fabric's long combinational paths need pipeline
  registers for a high clock (BriansArch's valid flags make that safe in the
  groups).
* Faster paths if needed: the fabric accepts one request per cycle, and the
  CPU port has one transaction in flight.

## Packages and boards

The chip is sold as two 4-die packages. `board/pinout.py` is the single definition of both ball maps
(45 × 45 mm, 1,764 balls at 1.0 mm): it writes [docs/PINOUT.md](docs/PINOUT.md), the ball tables and the KiCad
footprint, and checks that every supply has enough balls and that the two packages' link balls are mirror
images. [docs/POWER_BUDGET.md](docs/POWER_BUDGET.md) is the power each machine's board is designed against
(limits, not measurements). `board/kit.py` is the shared toolkit the motherboard repositories use to generate
their KiCad files; the first board is in
[BriansCondomBoxComputer](https://github.com/bcroner/BriansCondomBoxComputer).

The ball maps include USB, Ethernet and audio balls that the RTL does not drive yet: the package needs I/O
blocks for them before those balls mean anything.
