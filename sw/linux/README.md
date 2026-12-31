`fw_payload.bin.gz`: OpenSBI 1.6 with Linux 6.12 and a BusyBox 1.36.1
userspace (static glibc), device tree for 4 harts and 64 MB. Built unchanged
by BriansRISCV's `HARTS=4 sw/linux/build.sh` at commit 91030e2, which fetches
the sources (github.com: torvalds/linux v6.12, riscv-software-src/opensbi
v1.6, mirror/busybox 1_36_1) and holds the kernel configuration. Linux and
BusyBox are under the GPL version 2, OpenSBI under the BSD 2-clause license,
glibc under the LGPL version 2.1.

`boot.sh`: boots it on the simulated chip (`make linux`).
