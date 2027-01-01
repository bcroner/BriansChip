# BriansChip build and verification.
#   make lint        Verilator lint of the whole chip, all warnings (small configuration)
#   make lint-full   lint of the chip at full size (256 groups, 128 HBM channels, 16 DMA channels; groups as black boxes)
#   make build       chip simulator (2 GPU groups of 32 units, 4 HBM channels, 2 DMA channels)
#   make sw          the C programs: hello and smp_demo (4 harts), irq_test, irq_atomic, boner_demo, boner_selftest
#                    and boner_stress (3SAT accelerator), gpu_demo
#   make isa         official riscv-tests on the chip's CPU (through the caches and HBM model):
#                    rv64ui/um/ua/uc/uf/ud/mi/si
#   make isa-vm      the Sv39 virtual-memory riscv-tests (ui/um/ua/uc/uf/ud; slow, needs picolibc)
#   make pkg2-lint   lint of the second package (docs/PACKAGE2.md), all warnings
#   make pkg8        all eight dies; needs bcroner/BriansBonerCores at $(BONERCORES)
#   make pkg2        both packages together: CPUs, graphics, computing, screens
#   make linux       boot Linux to a shell (hours; saves checkpoints, run it again to go on)
#   make board-lib   the chip as a library, for BriansSupercompute's two-package board simulation
#   make test        all of the above but lint-full

CPU := rtl/cpu/riscv_mclass_pkg.sv rtl/cpu/tage_predictor.sv rtl/cpu/fetch_10wide.sv rtl/cpu/decode_10wide.sv \
       rtl/cpu/rename_10wide.sv rtl/cpu/issue_queue.sv rtl/cpu/phys_regfile.sv rtl/cpu/exec_21pipe_engine.sv \
       rtl/cpu/fpu.sv rtl/cpu/rob_640.sv rtl/cpu/tlb_sv39.sv rtl/cpu/pmp_check.sv rtl/cpu/riscv_mclass_top.sv rtl/cpu/l1d_cache.sv rtl/cpu/l1i_cache.sv \
       rtl/cpu/riscv_soc_tile.sv rtl/cpu/cpu_cluster.sv
GPU := rtl/gpu/benes_network.sv rtl/gpu/nand_unit_xbar.sv rtl/gpu/nand_unit_hier.sv rtl/gpu/nand_group.sv
CHIP := rtl/chip/clock_gate.sv rtl/chip/reset_sync.sv rtl/chip/hbm_queue.sv rtl/chip/hbm_share.sv rtl/chip/chip_fabric.sv rtl/chip/uart16550.sv rtl/chip/plic.sv rtl/chip/chip_periph.sv \
        rtl/chip/gpu_dma.sv rtl/chip/gpu_ctrl.sv rtl/chip/pcie_ep.sv rtl/chip/brians_chip.sv
BONER := rtl/boner/boner_core.sv rtl/boner/boner_dma_2sat.sv rtl/boner/boner_cluster.sv rtl/boner/boner_cdcl_dispatcher.sv rtl/boner/boner_cdcl_hbm_top.sv rtl/boner/boner_omnibus_mmio.sv rtl/boner/boner_hbm_streamer_4k.sv
RTL := $(CPU) $(GPU) $(BONER) $(CHIP)
# the second package (docs/PACKAGE2.md): BriansOmnibus x2 and BWGFGPU x2
PKG  := rtl/pkg2/pkg_link_pkg.sv rtl/pkg2/pkg_fifo.sv rtl/pkg2/pkg_link.sv rtl/pkg2/pkg_router.sv rtl/pkg2/pkg_port.sv
PKG2 := $(sort $(wildcard rtl/omnibus/*.sv)) $(sort $(wildcard rtl/bwgf/*.sv)) $(PKG) rtl/pkg2/pkg_dma.sv rtl/pkg2/omnibus_die.sv \
        rtl/pkg2/bwgf_stream.sv rtl/pkg2/bwgf_die.sv rtl/pkg2/package2.sv
FAB  := rtl/chip/clock_gate.sv rtl/chip/reset_sync.sv rtl/chip/hbm_queue.sv rtl/chip/chip_fabric.sv
DEFS := +define+BRV_RESET_PC=64\'h1000
# -Wno-SIMILARNAME only where this Verilator knows the warning (newer than Ubuntu's 5.020)
WNO := $(shell echo 'module t; endmodule' > /tmp/wno_t.sv; verilator --lint-only -Wno-SIMILARNAME /tmp/wno_t.sv >/dev/null 2>&1 && echo -Wno-SIMILARNAME)

# simulated configuration
SIMP := -GGROUPS=2 -GUNITS=32 -GNCH=4 -GDMA_CH=2 -GLANES=4
SIMD := -DTB_GROUPS=2 -DTB_UNITS=32 -DTB_NCH=4 -DTB_TW=4

JOBS  ?= 2
# Ubuntu's name for the compiler, or Homebrew's
RVGCC ?= $(shell command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 && echo riscv64-unknown-elf-gcc || echo riscv64-elf-gcc)
RVFLAGS := -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles
RVTESTS_COMMIT := d11abcf43810c3f3abcb3e033d4b7de165cd07e7
ISA_SKIP := rv64mi-p-breakpoint rv64ui-p-ma_data rv64ui-v-ma_data
SIM := obj_dir/Vbrians_chip

.PHONY: lint lint-full build boot-sim linux sw isa isa-vm pkg2 pkg2-lint pkg8 pcie-ep-test test clean

lint:
	verilator --lint-only -Wall $(WNO) $(DEFS) -GGROUPS=2 -GUNITS=4 -GNCH=4 -GDMA_CH=2 -GLANES=2 --top-module brians_chip $(RTL)
	verilator --lint-only -Wall $(WNO) --top-module boner_soc_256 rtl/boner/boner_core.sv rtl/boner/boner_cluster.sv rtl/boner/boner_soc_256.sv

# The program that answers a BriansSupercompute host over the endpoint's mailbox
# (run from that repo: its make board-test joins the two packages at the link)
pcie-board-sw: build/sw/pcie_board.elf

# The PCIe endpoint on its own: this chip as a device of a BriansSupercompute
# board (rtl/chip/pcie_ep.sv)
pcie-ep-test: obj_pcie_ep/Vpcie_ep
	obj_pcie_ep/Vpcie_ep

obj_pcie_ep/Vpcie_ep: rtl/chip/pcie_ep.sv tb/tb_pcie_ep.cpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wall $(WNO) --top-module pcie_ep --Mdir obj_pcie_ep \
	  -GBAR_BYTES="64'h100_0000" -CFLAGS "-O2 -std=c++17" rtl/chip/pcie_ep.sv $(CURDIR)/tb/tb_pcie_ep.cpp

lint-full:
	verilator --lint-only -Wall $(WNO) $(DEFS) -GGROUPS=256 -GUNITS=256 -GNCH=128 -GDMA_CH=16 -GLANES=4 --top-module brians_chip \
	  $(CPU) lint/nand_group_blackbox.sv $(BONER) $(CHIP)

# Verilator 5.054 crashes (endless recursion in its expand step) on the GPU
# unit's switch. Try one unit first, about a second, and leave that step out
# only where it crashes.
build/vlflags: rtl/gpu/nand_unit_hier.sv
	@mkdir -p build
	@if verilator -O2 --cc -Wno-fatal -Wno-lint -Wno-style --Mdir build/probe --top-module nand_unit_hier $< >build/probe.log 2>&1; \
	  then : > $@; else echo "-fno-expand" > $@; echo "this Verilator crashes on the GPU unit: building with -fno-expand"; fi
$(SIM): $(RTL) tb/tb_chip.cpp sim/*.hpp build/vlflags
	verilator -O2 $$(cat build/vlflags) --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style $(DEFS) $(SIMP) \
	  --top-module brians_chip $(RTL) tb/tb_chip.cpp -CFLAGS "-O1 -std=c++20 -I$(CURDIR)/sim $(SIMD)"

build: $(SIM)

# The chip verilated as a library ($(BOARD_LIB)/libVbrians_chip.a and
# Vbrians_chip.h), for a testbench that holds this chip beside another model:
# BriansSupercompute's tb/tb_board.cpp joins the two packages at the PCIe link.
# Same RTL and, by default, the same configuration as the simulator above
# (TB_NCH and TB_TW in $(BOARD_LIB)/tbflags). A long run on the other side (its
# Linux boot) can ask for a lighter chip, e.g.
#   make board-lib BOARD_LIB=obj_lib_light BOARD_SIMP="-GNUM_CORES=1 -GGROUPS=1 -GUNITS=32 -GNCH=4 -GDMA_CH=2 -GLANES=4"
# which keeps the endpoint, fabric, HBM ports and one hart and so the whole path
# the link exercises.
BOARD_LIB  ?= obj_lib
BOARD_SIMP ?= $(SIMP)
board-lib: $(BOARD_LIB)/libVbrians_chip.a

$(BOARD_LIB)/libVbrians_chip.a: $(RTL)
	@mkdir -p build
	@if verilator -O2 --cc -Wno-fatal -Wno-lint -Wno-style --Mdir build/probe --top-module nand_unit_hier rtl/gpu/nand_unit_hier.sv >build/probe.log 2>&1; \
	  then : > build/vlflags; else echo "-fno-expand" > build/vlflags; fi
	verilator -O2 $$(cat build/vlflags) --cc --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style $(DEFS) $(BOARD_SIMP) \
	  --Mdir $(BOARD_LIB) --top-module brians_chip $(RTL) -CFLAGS "-O1 -std=c++20"
	echo "$(SIMD)" > $(BOARD_LIB)/tbflags

# The same chip with a small GPU (idle while Linux boots), tuned for long runs
# and able to save and restore the whole machine (+save, +restore).
BOOT := obj_boot/Vbrians_chip
BOOT_THREADS ?= 1
$(BOOT): $(RTL) tb/tb_chip.cpp sim/*.hpp
	@mkdir -p build
	@if verilator -O2 --cc -Wno-fatal -Wno-lint -Wno-style --Mdir build/probe --top-module nand_unit_hier rtl/gpu/nand_unit_hier.sv >build/probe.log 2>&1; \
	  then : > build/vlflags; else echo "-fno-expand" > build/vlflags; echo "this Verilator crashes on the GPU unit: building with -fno-expand"; fi
	verilator -O3 $$(cat build/vlflags) --savable --threads $(BOOT_THREADS) --cc --exe --build -j $(JOBS) --Mdir obj_boot -Wno-fatal -Wno-lint -Wno-style $(DEFS) \
	  -GGROUPS=2 -GUNITS=4 -GNCH=4 -GDMA_CH=2 -GLANES=4 --top-module brians_chip $(RTL) tb/tb_chip.cpp \
	  -MAKEFLAGS "OPT_FAST=-O2 OPT_GLOBAL=-O2" -CFLAGS "-std=c++20 -I$(CURDIR)/sim -DTB_SAVABLE -DTB_GROUPS=2 -DTB_UNITS=4 -DTB_NCH=4 -DTB_TW=4"

boot-sim: $(BOOT)

linux:
	sh sw/linux/boot.sh

build/sw/%.elf: sw/%.c sw/crt0.S sw/link.ld sw/brv.h sw/brc.h sw/boner_mmio.h sw/boner_test.c
	mkdir -p build/sw
	$(RVGCC) $(RVFLAGS) -O2 -ffreestanding -Wl,--no-warn-rwx-segments -T sw/link.ld sw/crt0.S $< -o $@

build/sw/irq_test.elf: sw/irq_test.S sw/link.ld
	mkdir -p build/sw
	$(RVGCC) $(RVFLAGS) -Wl,--no-warn-rwx-segments -T sw/link.ld $< -o $@

sw: $(SIM) build/sw/hello.elf build/sw/gpu_demo.elf build/sw/smp_demo.elf build/sw/irq_test.elf build/sw/boner_demo.elf build/sw/boner_selftest.elf build/sw/boner_stress.elf build/sw/irq_atomic.elf
	$(SIM) +elf=build/sw/hello.elf +elf=build/sw/smp_demo.elf +elf=build/sw/irq_test.elf +elf=build/sw/boner_demo.elf +elf=build/sw/boner_selftest.elf +elf=build/sw/boner_stress.elf +elf=build/sw/irq_atomic.elf +maxcycles=50000000
	$(SIM) +gpu +elf=build/sw/gpu_demo.elf

build/riscv-tests:
	git clone --recursive https://github.com/riscv-software-src/riscv-tests build/riscv-tests
	cd build/riscv-tests && git checkout -q $(RVTESTS_COMMIT) && git submodule update -q --init --recursive

isa: $(SIM) build/riscv-tests
	mkdir -p build/isa
	cd build/riscv-tests/isa && for s in rv64ui rv64um rv64ua rv64uc rv64uf rv64ud rv64mi rv64si; do for f in $$s/*.S; do \
	  n=$$s-p-$$(basename $$f .S); case " $(ISA_SKIP) " in *" $$n "*) continue;; esac; \
	  $(RVGCC) $(RVFLAGS) -fvisibility=hidden -I../env/p -Imacros/scalar -T../env/p/link.ld $$f -o $(CURDIR)/build/isa/$$n || exit 1; \
	done; done
	$(SIM) $$(for e in build/isa/*-p-*; do echo +elf=$$e; done) +maxcycles=2000000

# Sv39 virtual-memory riscv-tests (user mode under the env's page tables). About
# a million cycles each through the HBM model, so this is not part of make test.
isa-vm: $(SIM) build/riscv-tests
	mkdir -p build/isa
	cd build/riscv-tests/isa && for s in rv64ui rv64um rv64ua rv64uc rv64uf rv64ud; do for f in $$s/*.S; do \
	  n=$$s-v-$$(basename $$f .S); case " $(ISA_SKIP) " in *" $$n "*) continue;; esac; \
	  $(RVGCC) $(RVFLAGS) -fvisibility=hidden -DENTROPY=0x$$(echo $$n | md5sum | cut -c 1-7) -std=gnu99 -O2 --specs=picolibc.specs \
	    -I../env/v -Imacros/scalar -T../env/v/link.ld ../env/v/entry.S ../env/v/*.c $$f -o $(CURDIR)/build/isa/$$n || exit 1; \
	done; done
	$(SIM) $$(for e in build/isa/*-v-*; do echo +elf=$$e; done) +maxcycles=4000000

pkg2-lint:
	verilator --lint-only -Wall $(WNO) lint/pkg2.vlt -GNCH=8 -GLANES=8 --top-module package2 $(PKG2) $(FAB) $(BONER)

SIM2 := obj_dir/pkg2/Vtwo_packages
$(SIM2): $(RTL) $(PKG2) tb/two_packages.sv tb/tb_two_packages.cpp sim/*.hpp build/vlflags
	mkdir -p obj_dir/pkg2
	verilator -O2 $$(cat build/vlflags) --cc --exe --build -j $(JOBS) -Mdir obj_dir/pkg2 -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD $(DEFS) -GNCH=4 -GUNITS=32 \
	  --top-module two_packages $(RTL) $(PKG2) tb/two_packages.sv $(CURDIR)/tb/tb_two_packages.cpp \
	  -CFLAGS "-O1 -std=c++20 -I$(CURDIR)/sim -DTB_NCH=4 -DTB_UNITS=32"

build/pkg2/omni%.elf: sw/pkg2/omni%.c sw/pkg2/crt0.S sw/pkg2/pkg2.h sw/brc.h sw/link.ld
	mkdir -p build/pkg2
	$(RVGCC) -march=rv64imafd_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles -O2 -ffreestanding -Wall \
	  -Wl,--no-warn-rwx-segments -T sw/link.ld sw/pkg2/crt0.S $< -o $@

build/pkg2/arch.elf: sw/pkg2/arch.c sw/crt0.S sw/pkg2/pkg2.h sw/link.ld
	mkdir -p build/pkg2
	$(RVGCC) $(RVFLAGS) -O2 -ffreestanding -Wall -Wl,--no-warn-rwx-segments -T sw/link.ld sw/crt0.S $< -o $@

# fast memory, slow memory, and memory with a different delay for every read
pkg2: $(SIM2) build/pkg2/omni0.elf build/pkg2/omni1.elf build/pkg2/arch.elf
	$(SIM2) build/pkg2/omni0.elf build/pkg2/omni1.elf build/pkg2/arch.elf +lat=60 +jitter=40 +ppm=build/pkg2/screen0.ppm
	$(SIM2) build/pkg2/omni0.elf build/pkg2/omni1.elf build/pkg2/arch.elf +lat=5 +jitter=0
	$(SIM2) build/pkg2/omni0.elf build/pkg2/omni1.elf build/pkg2/arch.elf +lat=20 +jitter=90

# All eight dies: package 1 comes from a clone of bcroner/BriansBonerCores
BONERCORES ?= ../BriansBonerCores
P1   := $(BONERCORES)/obj_pkg
SIM8 := obj_dir/pkg8/Vpackage2
P8   := build/pkg8
$(P1)/Vbonercores_pkg: FORCE
	$(MAKE) -C $(BONERCORES) pkg-sim
FORCE:
$(SIM8): $(PKG2) $(FAB) $(BONER) tb/tb_eight_dies.cpp sw/pkg8/eight.h $(P1)/Vbonercores_pkg
	for f in pkg_link_pkg pkg_fifo; do cmp rtl/pkg2/$$f.sv $(BONERCORES)/rtl/pkg/$$f.sv || exit 1; done
	mkdir -p obj_dir/pkg8
	verilator -O2 --cc --exe --build -j $(JOBS) -Mdir obj_dir/pkg8 -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD $(DEFS) -GNCH=4 \
	  --top-module package2 $(PKG2) $(FAB) $(BONER) $(CURDIR)/tb/tb_eight_dies.cpp $(abspath $(P1))/Vbonercores_pkg__ALL.a \
	  -CFLAGS "-O1 -std=c++20 -I$(abspath $(P1))"
$(P8)/omni0.elf $(P8)/omni1.elf $(P8)/omni_quiet.elf: $(P8)/%.elf: sw/pkg8/%.c sw/pkg8/eight.h sw/pkg2/crt0.S sw/pkg2/pkg2.h sw/link.ld
	mkdir -p $(P8)
	$(RVGCC) -march=rv64imafd_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles -O2 -ffreestanding -Wall \
	  -Wl,--no-warn-rwx-segments -T sw/link.ld sw/pkg2/crt0.S $< -o $@
$(P8)/cpu.elf $(P8)/agi.elf $(P8)/cpu_quiet.elf: $(P8)/%.elf: sw/pkg8/%.c sw/pkg8/eight.h
	mkdir -p $(P8)
	$(RVGCC) -march=rv64imc_zicsr_zifencei -DNUM_HARTS=2 -mabi=lp64 -mcmodel=medany -O2 -nostdlib -nostartfiles -ffreestanding -fno-builtin \
	  -Wl,--no-warn-rwx-segments -I$(BONERCORES)/sw -I$(BONERCORES)/sw/libc_shim -T $(BONERCORES)/sw/link.ld $(BONERCORES)/sw/crt0.S $< -o $@
ELF8 := $(P8)/cpu.elf $(P8)/agi.elf $(P8)/omni0.elf $(P8)/omni1.elf
QUIET8 := $(P8)/cpu_quiet.elf $(P8)/agi.elf $(P8)/omni_quiet.elf $(P8)/omni_quiet.elf
pkg8: $(SIM8) $(ELF8) $(QUIET8)
	$(SIM8) $(QUIET8) +quiet
	$(SIM8) $(ELF8) +lat=60 +jitter=40 +ppm=$(P8)/screen0.ppm
	$(SIM8) $(ELF8) +lat=5 +jitter=0 +pkglat=3
	$(SIM8) $(ELF8) +lat=20 +jitter=90 +pkglat=60

test: lint pkg2-lint build sw isa pcie-ep-test pcie-board-sw pkg2

clean:
	rm -rf obj_dir obj_boot build
