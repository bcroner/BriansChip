#!/bin/bash
# Counts how often package 2's signals switch while make pkg8's programs run: cov_cpu.dat (from cycle
# 40000) and cov_gfx.dat (while both GPUs draw) in the work folder. Run make pkg8 first. About 90 minutes.
#   bash synth/pkg2/activity.sh [work folder]        BONERCORES=path as for make pkg8
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
W=$(realpath -m "${1:-$REPO/build/synth_pkg2}"); BC=$(realpath "${BONERCORES:-$REPO/../BriansBonerCores}"); mkdir -p "$W"
python3 - "$REPO" "$W" <<'P'
import sys
repo, w = sys.argv[1:]
def change(text, *pairs):
    for a, b in pairs:
        assert a in text, a
        text = text.replace(a, b, 1)
    return text
eval1 = "        a->clk = b->clk = 1;\n        a->eval(); b->eval();\n"
tb = change(open(repo + "/tb/tb_eight_dies.cpp").read(),
    ('#include "verilated.h"\n', '#include "verilated.h"\n#include "verilated_cov.h"\n'),
    ('"../sw/pkg8/eight.h"', '"eight.h"'),
    (eval1, eval1 + '''        {
            static uint64_t t0 = 0; static int w = 0;
            if (w == 0 && cyc == 40000) { VerilatedCov::zero(); t0 = cyc; w = 1; }
            if (w == 1 && cyc == t0 + 20000) { VerilatedCov::write("cov_cpu.dat"); w = 2; }
            if (w == 2 && mem[GFX1].writes > 1500) { VerilatedCov::zero(); t0 = cyc; w = 3; }
            if (w == 3 && cyc == t0 + 20000) { VerilatedCov::write("cov_gfx.dat"); std::exit(0); }
        }
'''))
open(w + "/tb_activity.cpp", "w").write(tb)
c = open(repo + "/sw/pkg8/cpu.c").read()                    # without the CPU die's own long tests
i, j = c.index("    test_dma();"), c.index("    wait_both(1);")
open(w + "/cpu_short.c", "w").write(change(c[:i] + c[j:], ("    test_sc();\n    test_arch();\n", "")))
P
cd "$REPO"
F=$(make -n pkg2-lint | tr ' ' '\n' | grep '^rtl/.*sv$')
verilator -O2 --cc --exe --build -j 2 --coverage-toggle -Mdir "$W/activity" -Wno-fatal -Wno-lint -Wno-style -Wno-TIMESCALEMOD \
  "+define+BRV_RESET_PC=64'h1000" -GNCH=4 --top-module package2 $F "$W/tb_activity.cpp" "$BC/obj_pkg/Vbonercores_pkg__ALL.a" \
  -CFLAGS "-O1 -std=c++20 -I$BC/obj_pkg -I$REPO/sw/pkg8"
"${RVGCC:-riscv64-unknown-elf-gcc}" -march=rv64imc_zicsr_zifencei -DNUM_HARTS=2 -mabi=lp64 -mcmodel=medany -O2 -nostdlib -nostartfiles \
  -ffreestanding -fno-builtin -Wl,--no-warn-rwx-segments -I"$BC/sw" -I"$BC/sw/libc_shim" -Isw/pkg8 -T "$BC/sw/link.ld" "$BC/sw/crt0.S" "$W/cpu_short.c" -o "$W/cpu_short.elf"
cd "$W"; P="$REPO/build/pkg8"
activity/Vpackage2 cpu_short.elf "$P/agi.elf" "$P/omni0.elf" "$P/omni1.elf"
