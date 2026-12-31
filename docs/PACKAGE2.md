# Two packages, eight dies

The system is two packages of four dies. Each die has its own 32 GB of memory, 256 GB in all.

```mermaid
flowchart LR
    subgraph P1["Package 1 (bcroner/BriansBonerCores)"]
        AGI["0 BriansAGIOptimizer"]
        CPU["1 BriansRISCV-256"]
        ARCH["2 BriansArch<br/>all GPU computing"]
        SUP["3 BriansSupercompute"]
    end
    subgraph P2["Package 2 (this repository, rtl/pkg2)"]
        O0["4 BriansOmnibus 0"]
        O1["5 BriansOmnibus 1"]
        G0["6 BWGFGPU 0"]
        G1["7 BWGFGPU 1"]
    end
    ARCH <== "package link" ==> O0
    G0 --> S0["screen 0"]
    G1 --> S1["screen 1"]
```

Inside a package every die has a link to the other three (not drawn).

| Rule | How it is built |
|---|---|
| Only BWGFGPU drives screens | Only the two BWGFGPU dies have screen outputs. No other die has a display port. |
| General GPU computing goes to BriansArch | Programs send compute jobs to die 2 over the links, as `sw/pkg2/omni0.c` does. This is a software rule: BWGFGPU's shader cores are for drawing, and the hardware does not stop a program from using them otherwise. |
| The packages talk to each other | One link joins BriansArch and BriansOmnibus 0. Messages from the other dies pass through those two. |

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
| `[43:0]` | the address that die uses itself; memory starts at `0x8000_0000` |

`DIE(n)` in `sw/pkg2/pkg2.h` gives the window. Useful targets:

| Address in the die | Die | What |
|---|---|---|
| `0x8000_0000` | any | memory, 32 GB |
| `0x2000_0000`, `0x100_0000_0000` | 2 | BriansArch controller and NAND groups (README) |
| `0x4000_0000` | 6, 7 | BWGFGPU registers (docs/PROGRAMMING.md in bcroner/BWGFGPU) |

- Access to another die is one doubleword at a time, uncached. The CPU waits for the answer, so a write is in
  place before the next one starts.
- BriansOmnibus and BriansArch drop their cached copy of a line when another die writes it, so a core can
  wait on a flag in its own memory at no cost to the links.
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
| `rtl/omnibus/` | bcroner/BriansOmnibus, branch `finish-omnibus`, 6b7ac18 | memory above 2 GB, a port for other dies, invalidation when another die writes, core numbers that start at 4 on the second die |
| `rtl/bwgf/` | bcroner/BWGFGPU, branch `finish-v1.7`, f88bc9e | the screen has its own memory port in `bwgfgpu_top.sv`, so other reads cannot hold it up |

Both come from the finished branches, not `main`: on `main` the BriansOmnibus core has no load, store or branch
instructions, and BWGFGPU does not compile.

## Test

```
make pkg2-lint   # all warnings
make pkg2        # both packages running together
```

`make pkg2` simulates all of package 2 and the BriansArch die of package 1 (`tb/two_packages.sv`), with memory
delays that vary from read to read. The programs in `sw/pkg2`:

1. find the other dies and pass 32 messages each way between the two CPU dies;
2. wake four cores that are waiting on a cached flag with one write from the other CPU die;
3. receive a message sent by the BriansArch die's own CPU across the package link;
4. have BriansArch add two 64-bit numbers on its NAND gates;
5. use the sum as the background colour of a picture, half drawn by each GPU into one frame, and show it;
6. have BWGFGPU 1 draw the same picture alone and show it on screen 1.

The testbench decodes both screen signals. Every pixel must match memory, and the picture drawn by two GPUs must equal
the one drawn by one.

## Not done yet

- **Package 1's own links are being built separately.** Two branches of bcroner/BriansBonerCores, `finish-package-links` and
  `package-links-and-gc-core`, each join its four dies, with block transfers and interrupts between dies. Neither
  is merged, and neither uses this package's messages, so the two packages still have to be fitted
  together. In the simulation here, requests to dies 0, 1 and 3 read all ones.
- **Real links.** Bandwidth here is one doubleword per round trip per die. A product needs PCIe or UCIe IP, and block transfers (DMA)
  between dies.
- **3SAT on BriansOmnibus.** Its built-in accelerator can search only problems that fit its registers' own table: the port for
  reading clauses from memory is not connected on these dies. Use BriansSupercompute or the BriansArch die's copy.
- **Interrupts between dies.** Programs wait on memory or registers.
- **Linux.** BriansOmnibus has no supervisor mode or page tables, so package 2 runs bare-metal programs. Linux
  runs on the BriansRISCV cores in package 1.
- **Caches.** BriansOmnibus has 2 KB of instruction and 2 KB of data cache per core. The shared L2 and L3 in its
  `docs/CACHE_HIERARCHY.md` are not built.
- **Screen format.** BWGFGPU puts out DVI-style TMDS at one pixel per clock, and draws in windows of up to 128 x 128 pixels. A laptop panel needs eDP.
- **Storage.** Package 1 gives every die a 4 TB drive. None is specified for package 2.
- **Size and power.** Package 2 has not been synthesised.
