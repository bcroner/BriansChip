`fw_payload.bin.gz`: OpenSBI 1.6 with Linux 6.12 and a BusyBox 1.36.1
userspace (static glibc), device tree for 4 harts and 64 MB. Built by
BriansRISCV's `HARTS=4 sw/linux/build.sh` at commit 91030e2, with
`--timebase 100000000` added to its `make_dts.py` line. The chip's `mtime`
counts clock cycles, so this declares a 100 MHz clock and gives a timer tick
every 400,000 cycles; at the script's 10 MHz the ticks (every 40,000 cycles)
take most of the four harts' time with 100-cycle memory. The script fetches
the sources (github.com: torvalds/linux v6.12, riscv-software-src/opensbi
v1.6, mirror/busybox 1_36_1) and holds the kernel configuration. Linux and
BusyBox are under the GPL version 2, OpenSBI under the BSD 2-clause license,
glibc under the LGPL version 2.1.

`boot.sh`: boots it on the simulated chip (`make linux`).
