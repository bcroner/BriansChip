#!/bin/bash
# Maps package 2's dies to ASAP7 cells and writes results.json (then: estimate.py --write).
#   bash synth/pkg2/run.sh [work folder]        about two hours on 2 cores, 1 GB of downloads
# Switching activity is read from cov_cpu.dat and cov_gfx.dat in the work folder when present
# (activity.sh makes them); without them the power table is left empty.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
W=$(realpath -m "${1:-$REPO/build/synth_pkg2}"); mkdir -p "$W/lib"; cd "$W"
OSS=2026-12-01
if [ -z "${YOSYS:-}" ]; then
  [ -x oss/oss-cad-suite/bin/yosys ] || { mkdir -p oss; curl -fL "https://github.com/YosysHQ/oss-cad-suite-build/releases/download/$OSS/oss-cad-suite-linux-x64-${OSS//-/}.tgz" | tar xz -C oss; }
  export YOSYS="$W/oss/oss-cad-suite/bin/yosys"
fi
B=https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/master/flow/platforms/asap7/lib/NLDM/asap7sc7p5t_
for f in AO_RVT_TT_nldm_211120.lib.gz INVBUF_RVT_TT_nldm_220122.lib.gz OA_RVT_TT_nldm_211120.lib.gz SIMPLE_RVT_TT_nldm_211120.lib.gz; do
  [ -f "lib/${f%.gz}" ] || curl -fL "$B$f" | gunzip > "lib/${f%.gz}"
done
[ -f lib/SEQ_RVT_TT_nldm_220123.lib ] || curl -fL "${B}SEQ_RVT_TT_nldm_220123.lib" -o lib/SEQ_RVT_TT_nldm_220123.lib

elab() { # name, top, slang options, files
  local n=$1 t=$2 o=$3; shift 3
  (cd "$REPO" && "$YOSYS" -m slang -q -p "read_slang --keep-hierarchy -DSYNTHESIS --unroll-limit=400000 --allow-use-before-declare $o --top $t $*; proc; opt -fast; memory -nomap; opt -fast; write_json $W/$n.json; write_rtlil $W/$n.il")
}
cd "$REPO"
P=$(echo rtl/pkg2/{pkg_link_pkg,pkg_fifo,pkg_link,pkg_router,pkg_port,pkg_dma}.sv rtl/chip/{clock_gate,reset_sync,hbm_queue,chip_fabric}.sv)
elab gfx bwgf_die "" $P rtl/bwgf/*.sv rtl/pkg2/bwgf_stream.sv rtl/pkg2/bwgf_die.sv
# the 3SAT accelerator inside BriansOmnibus takes longest, so it is mapped on its own
elab omni omnibus_die "--blackboxed-module boner_omnibus_mmio" $P rtl/omnibus/*.sv rtl/boner/*.sv rtl/pkg2/omnibus_die.sv
elab boner boner_omnibus_mmio "" rtl/boner/*.sv
cd "$W"
python3 "$HERE/map.py" omni omnibus_die
python3 "$HERE/map.py" gfx bwgf_die
python3 "$HERE/map.py" boner boner_omnibus_mmio
python3 "$HERE/map_arith.py"
python3 "$HERE/collect.py"
