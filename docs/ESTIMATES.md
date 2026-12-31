# BriansChip: size, area, power and floorplan estimates

These are estimates from the RTL's structure, not from synthesis. Each block's
storage bits and selectors are counted at 24 transistors per flip-flop and 6
per 2-to-1 multiplexer, the same method as BriansArch's README. Treat them as
good to about +-30%.

## Transistors

| block | transistors | how |
|---|---|---|
| 256 BriansArch groups (hierarchical units, 12 exports per cluster) | 70.7 billion | 0.276 billion per group (BriansArch README) |
| 4 BriansRISCV cores | 0.25 billion | about 55 million per core (the 640-entry reorder buffer in flip-flops with 10 read and 10 write ports is 78% of it), plus about 8 million for each 32 KB L1I |
| chip fabric | 0.04 billion | 128 request queues of 8 x 607 bits; read data from 128 channels to 65 masters |
| GPU controller and 16 DMA channels | 0.005 billion | line buffers, group bus selection |
| BriansBonerCores 3SAT accelerator | about 0.01 billion | about 260,000 storage bits (4 small cores' registers, vector registers and memories, the CDCL clause table, its 4,096-level decision stack and 4,096-variable assignment banks) plus the streamer's 16-lane propagation logic |
| boot ROM, CLINT, PLIC, UART | < 0.001 billion | |
| **total** | **about 71 billion** | the groups are 99.6% |

The HBM controllers and PHYs are vendor IP and are not counted.

## Area

* Reticle limit: 26 x 33 mm = 858 mm^2 (half of that, 429 mm^2, with high-NA EUV).
* TSMC N2 high-density logic: about 313 million transistors per mm^2 at the
  cell level (TechInsights). Whole designs reach roughly 55-65% of that after
  placement, routing, power grid and clocking; for comparison, NVIDIA's
  B200 has 104 billion transistors on a reticle-sized die in N4P.

| item | mm^2 at N2 |
|---|---|
| logic: 71 billion at 170-200 million per mm^2 | 355-420 |
| 4 HBM3 PHYs, I/O ring, PLLs, power and test overhead (assumed) | 60-120 |
| **die** | **about 415-540** |

That fits the 858 mm^2 reticle with room for more groups or larger caches; it
would exceed a single high-NA field.

## Power

B200 is rated 1,000 W for 208 billion transistors in N4P, about 4.8 W per
billion transistors at full load. At that rate BriansChip would draw about
340 W at full activity in N4P, and less in N2 (TSMC describes N2 as up to 30%
more energy-efficient than N3). Two things change the picture:

* Activity: a NAND group only switches gates whose operands arrive (dataflow),
  and finishes a 64-bit add in about 50 cycles; idle groups are clock-gated and
  held in reset by the GPU controller, so they draw only leakage.
* The groups' configuration storage holds still during a run, so most of the
  flip-flops counted above do not toggle.

A real number needs synthesis, a placed netlist and switching activity from
simulation.

## Floorplan (sketch)

```
 +--------------------------------------------------------------+
 | HBM3 PHY |                                        | HBM3 PHY |
 |  stack 0 |  GPU groups   0..127 (8 x 16 tiles,    |  stack 2 |
 |----------|   about 1.5 mm^2 each)                 |----------|
 | HBM3 PHY |                                        | HBM3 PHY |
 |  stack 1 |========= fabric spine: HBM queues, ====|  stack 3 |
 |          |  DMA, GPU controller | CPU cluster     |          |
 |          |                      | (4 cores,~1.5mm^2)|          |
 |          |  GPU groups 128..255 (8 x 16 tiles)    |          |
 | I/O, PLL, boot ROM, UART, JTAG                               |
 +--------------------------------------------------------------+
```

* HBM PHYs on the two short edges (two stacks per edge, as on large GPUs).
* The fabric spine runs between the PHYs, so every pseudo-channel queue sits
  near its PHY; the CPU cluster and GPU controller sit on the spine.
* Groups tile the rest. Each group is self-contained (its Benes network
  stays inside the tile); only its configuration/read bus, clock, reset and
  done signal cross to the spine.

## Sources

* Reticle field: Semiconductor Engineering, "Are Larger Reticle Sizes On The Horizon?"
* N2 density: TechInsights, reported by Tom's Hardware ("Intel's 18A and TSMC's N2 process nodes compared")
* N2 power: TSMC technology pages; IEEE Spectrum on N2
* B200: AnandTech (208B transistors, 1000 W, N4P); IEEE Spectrum (two ~800 mm^2 dies)
* HBM3 interface (1024 bits, 32 pseudo-channels): Synopsys
