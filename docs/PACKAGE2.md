# Two packages, eight dies

The system is two packages of four dies. Each die has its own 32 GB of memory, 256 GB in all.

```mermaid
flowchart LR
    subgraph P1["Package 1 (bcroner/BriansBonerCores)"]
        CPU["0 BriansRISCV-256"]
        AGI["1 BriansAGIOptimizer"]
        SUP["2 BriansSupercompute"]
        ARCH["3 BriansArch<br/>all GPU computing"]
    end
    subgraph P2["Package 2 (this repository, rtl/pkg2)"]
        O0["4 BriansOmnibus 0"]
        O1["5 BriansOmnibus 1"]
        G0["6 BWGFGPU 0"]
        G1["7 BWGFGPU 1"]
    end
    CPU <== "package link" ==> O0
    G0 --> S0["screen 0"]
    G1 --> S1["screen 1"]
```

Inside a package every die has a link to the other three (not drawn).

| Rule | How it is built |
|---|---|
| Only BWGFGPU drives screens | Only the two BWGFGPU dies have screen outputs. No other die has a display port. |
| General GPU computing goes to BriansArch | Programs send compute jobs to die 3 over the links, as `sw/pkg2/omni0.c` does. This is a software rule: BWGFGPU's shader cores are for drawing, and the hardware does not stop a program from using them otherwise. |
| The packages talk to each other | One link joins the CPU die, BriansRISCV-256, and BriansOmnibus 0. Messages from the other dies pass through those two, so a screen needs only the CPU die, BriansOmnibus 0 and a BWGFGPU switched on. |

## Memory

| | Before | Now |
|---|---|---|
| Per memory chip | 16 GB | **8 GB** |
| Per die (4 chips) | 64 GB | **32 GB** |
| Package 1 | 256 GB | 128 GB |
| Package 2 | | 128 GB |
| Total | 256 GB | **256 GB**, over 8 dies |

If each die's memory is one module (LPCAMM2 in a laptop), that is four 32 GB modules per package: the four new ones
belong to package 2.

## Addresses

A program on any die reaches any other with one 64-bit address:

| Bits | Meaning |
|---|---|
| `[47]` | 1 = another die |
| `[46:44]` | die number, 0-7 |
| `[43:42]` | what in the die: 0 its address map, 1 accelerator registers, 2 doorbell (1 and 2: package 1 dies only) |
| `[41:0]` | the address that die uses itself; memory starts at `0x8000_0000` |

`DIE(n)`, `DIE_REG(n)` and `DIE_BELL(n)` in `sw/pkg2/pkg2.h` give the windows. The die numbers are those of BriansBonerCores'
links. Useful targets:

| Address in the die | Die | What |
|---|---|---|
| `0x8000_0000` | 0, 1, 4-7 | memory, 32 GB |
| registers, `0x000` | 1, 2 | the AGI engines (BriansBonerCores `docs/AGI_DIE.md`); BonerCore 3SAT (`docs/INTEGRATION.md`) |
| memory, `unit × 0x4000`; registers `0x00`-`0x20` | 3 | BriansBonerCores' BriansArch tile: load a unit by block copy, results and flags (`docs/LINKS.md` there) |
| `0x2000_0000`, `0x100_0000_0000` | 3 | this repository's full BriansArch die instead: controller and NAND groups (README) |
| `0x4000_0000` | 6, 7 | BWGFGPU registers (docs/PROGRAMMING.md in bcroner/BWGFGPU) |

- A load or store to another die moves one doubleword, uncached. The CPU waits for the answer, so within package 2 a write
  is in place before the next one starts. A write into package 1 is answered once it is on its way: later requests to the
  same die arrive after it, but read something back before telling a different die.
- BriansOmnibus and BriansArch drop their cached copy of a line when another die writes it, so a core can
  wait on a flag in its own memory at no cost to the links.
- Each BriansOmnibus die has a copy engine that moves blocks of any length between any two dies' memories while the cores work:
  `copy()` in `pkg2.h`. Addresses must be 64-byte aligned.
- Package 1's CPU and AGI dies reach package 2 with their own DMA and a 128 MB window (BriansBonerCores `docs/LINKS.md`).
- BriansOmnibus lets other dies use its memory only, not its devices.
- Atomic instructions work in a die's own memory only.

## Drawing on two GPUs

A BWGFGPU can draw into any die's memory. Two ways to use both:

- **One screen, twice the drawing.** Each GPU draws half of the frame (`SET_WINDOW`) into the memory of
  the GPU that shows it.
- **Two screens.** Each GPU draws and shows its own.

Keep the frame a GPU *shows* in that GPU's own memory. The screen reads ahead over eight requests at once from there; over the links
it gets one at a time, which cannot keep up with one pixel per clock.

## RTL

| File | |
|---|---|
| `rtl/pkg2/package2.sv` | the package: four dies, their links, memory ports, screens |
| `rtl/pkg2/omnibus_die.sv` | BriansOmnibus SoC with memory and links |
| `rtl/pkg2/bwgf_die.sv`, `bwgf_stream.sv` | BWGFGPU with memory, links and screen read-ahead |
| `rtl/pkg2/pkg_port.sv`, `pkg_router.sv` | a die's connection to the others |
| `rtl/pkg2/pkg_dma.sv` | the copy engine of a BriansOmnibus die |
| `rtl/pkg2/pkg_link.sv` | one direction of a link, as a fixed delay. Stands in for the PCIe 6.0 or UCIe controller and PHY |
| `rtl/chip/brians_chip.sv` | the BriansArch die; `LINKED = 1` turns its link ports on |

Memory inside each die goes through the same `chip_fabric.sv` as the BriansArch die.

**Why it cannot lock up.** Each die has at most one request to other dies open, so at most eight exist and
every queue holds eight. Requests and answers use separate networks. No die waits in a circle: memory
and BWGFGPU registers always answer, and only BriansArch's registers can wait for that die's own outgoing request, which
itself ends in one of those two.

### Files from other repositories

| Folder | From | Changes |
|---|---|---|
| `rtl/omnibus/` | bcroner/BriansOmnibus, branch `omnibus-linux-pmp-timing`, f0b8bb0 (floating point, supervisor mode, virtual memory, memory protection, shorter paths) | physical addresses of 48 bits in its small TLBs, caches and memory protection (`PAW`), so memory above 4 GB and other dies can be reached, a port for other dies, invalidation when another die writes, core numbers that start at 4 on the second die |
| `rtl/bwgf/` | bcroner/BWGFGPU, branch `multi-cycle-raster`, 8a03549 (divides and multiplies over several clocks; placed and routed block by block) | the screen has its own memory port in `bwgfgpu_top.sv`, so other reads cannot hold it up |

Both come from their newest working branches.

## Test

```
make pkg2-lint   # all warnings
make pkg2        # package 2 with this repository's full BriansArch die
make pkg8        # all eight dies; BONERCORES=path to a clone of bcroner/BriansBonerCores, branch eight-dies
```

`make pkg2` simulates all of package 2 and the BriansArch die of package 1 (`tb/two_packages.sv`), with memory
delays that vary from read to read. The programs in `sw/pkg2`:

1. find the other dies and pass 32 messages each way between the two CPU dies;
2. wake four cores that are waiting on a cached flag with one write from the other CPU die;
3. receive a message sent by the BriansArch die's own CPU across the package link;
4. have BriansArch add two 64-bit numbers on its NAND gates;
5. copy blocks to three other dies and back;
6. use the sum as the background colour of a picture, half drawn by each GPU into one frame, and show it;
7. have BWGFGPU 1 draw the same picture alone and show it on screen 1.

The testbench decodes both screen signals. Every pixel must match memory, and the picture drawn by two GPUs must equal
the one drawn by one.

`make pkg8` joins package 2 to the whole of BriansBonerCores' package 1, each simulated from its own repository, and runs
different programs on six of the dies at once (`sw/pkg8`):

| Die | Does |
|---|---|
| BriansRISCV-256 | carries all traffic between the packages; runs package 1's own test, reads both BWGFGPUs' registers, copies blocks to BWGFGPU and BriansOmnibus memory and back, and puts its own pixels at the bottom of both screens |
| BriansAGIOptimizer | network inference and training for the CPU die; answers BriansOmnibus 0 straight into its memory |
| BriansSupercompute | satisfiable and unsatisfiable searches, for BriansOmnibus 1 and then for the CPU die |
| BriansArch | NAND programs for BriansOmnibus 0 and then for the CPU die |
| BriansOmnibus 0, 1 | load BriansArch, the AGI die and Supercompute; floating point; draw with both GPUs |
| BWGFGPU 0, 1 | draw half each of one picture, then BWGFGPU 1 the whole; both screens are decoded and must match memory and each other |

A second program (`sw/pkg8/cpu_quiet.c`) switches off the AGI, Supercompute and BriansArch dies and puts a picture on the
screen with what is left. Requests for the dies that are off read all ones.

It runs with fast, slow and uneven memory, and with package links of 3, 20 and 60 cycles.

## Not done yet

- **Real links.** Each link is a delay line. A die of package 2 has one request open at a time, so a block copy moves 64 bytes per
  round trip, and the package link carries one request each way at a time for all of package 1. A product needs PCIe or UCIe IP, and more
  requests in flight.
- **The full BriansArch and Supercompute dies in package 1.** BriansBonerCores builds small stand-ins for both. `make pkg2` covers this
  repository's full BriansArch die, without the rest of package 1.
- **3SAT on BriansOmnibus.** Its built-in accelerator can search only problems that fit its registers' own table: the port for
  reading clauses from memory is not connected on these dies. Use BriansSupercompute or the BriansArch die's copy.
- **Interrupts into package 2.** Its programs wait on memory or registers. Package 1's CPU and AGI dies do get interrupts from doorbells.
- **Linux.** BriansOmnibus boots Linux in its own repository. Here it runs bare-metal programs; Linux runs on the
  BriansRISCV cores in package 1.
- **Caches.** BriansOmnibus has 2 KB of instruction and 2 KB of data cache per core. The shared L2 and L3 in its
  `docs/CACHE_HIERARCHY.md` are not built.
- **Screen format.** BWGFGPU puts out DVI-style TMDS at one pixel per clock, and draws in windows of up to 128 x 128 pixels. A laptop panel needs eDP.
- **Storage.** Package 1 gives every die a 4 TB drive. None is specified for package 2.
- **Clock speed.** [PACKAGE2_SIZE.md](PACKAGE2_SIZE.md) has the size, power and slowest paths from synthesis. BWGFGPU's
  rasteriser divides 96-bit numbers in one cycle, which limits the whole GPU to a few MHz until that is spread over many cycles.

## Lessons

| What went wrong or could have | What it taught |
|---|---|
| Both packages numbered their dies 0-3, in different orders | Two separately built designs need one shared file of numbers and message formats. `pkg_link_pkg.sv` is now identical in both repositories, and the build compares them. |
| Package 1 loads BriansArch with whole 64-byte lines; package 2 could only send 8 bytes, so it could not load it at all | Agree on transfer sizes before addresses. The copy engine and line writes were added for this. |
| BriansOmnibus caches 32-byte lines, and memory moves 64 | A line written from outside must be dropped from the caches twice, once for each half. |
| A write into package 1 is answered before it lands | Two dies told about it separately can see things in the wrong order. Read back first. |
| The package link first ended at the BriansArch die | It kept that die on for every web page. Put a shared path on a die that is always awake. |
| BriansOmnibus's new page-table walker accepted tables only in the first 2 GB of memory | Merging a newer core means looking for every place that assumed the old memory size, not only the ones that conflict. |
| Simulation passed at any clock we liked | It says nothing about speed. Synthesis found a path 100 times too slow on its first run; do it as soon as the RTL works. |
| Both repositories use the same module names | Simulating each package as its own model and joining them at the link avoids the clash, and matches how the hardware is split. |
| The newest BriansOmnibus ends physical addresses at 4 GB in three new blocks; our dies have 32 GB and reach other dies above that | A merge with no conflicts can still be wrong. The three blocks took a width parameter; nothing would have failed until a program used high memory. |
| The newest BriansOmnibus enforces memory protection, and our test turned on paging without allowing supervisor mode any memory | That is the standard's rule and the old core did not check it. A test that passes on a core that checks less proves less. |
| The first size estimate left wide multipliers out of the paths | It made the shader cores look faster than they were. Multipliers are now mapped in place. |
| A wait for a finished test read the result file of the run before | Delete or rename result files before starting the run that will write them. |
| With wires, BWGFGPU's rasteriser and ray tracer missed the screen clock by 0.5 to 0.7 ns, after passing on cell delays with room to spare | Cell delays say nothing about a control signal that reaches thousands of registers. Place and route before calling a clock met. Both now pass with 6% spare (bcroner/BWGFGPU docs/TIMING.md). |
| The fix cost clocks: the eight-die test's pictures take longer to draw | Speed in MHz and speed in frames are different numbers. Report both. |
| At the slow corner the GPU is 1.44 times slower than at the typical one: 375 MHz where the screen needs 541 | A clock quoted at a typical corner is not the clock a chip can be sold at. Every figure here now says which corner it is. |
| Placed as a whole, the GPU's blocks were late on reset and settings that cross a millimetre of wire | A block that meets its clock alone has assumed its inputs arrive early. Blocks now keep their own copies. |
