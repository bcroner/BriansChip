"""Puts what synthesis and simulation measured into results.json, for estimate.py. Runs in the work folder."""
import collections, glob, json, os, re, sys
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "results.json")

# ---- input and clock pin capacitance of every cell, fF
cap, clk = {}, {}
for f in glob.glob("lib/*.lib"):
    cell = pin = None
    for line in open(f):
        if m := re.match(r"\s*cell \(\"?(\w+)", line): cell = m[1]; cap[cell] = 0.0; pin = None
        elif m := re.match(r"\s*pin \(\"?(\w+)", line): pin = m[1]
        elif (m := re.match(r"\s*capacitance : \"?([\d.]+)", line)) and pin:
            if pin == "CLK": clk[cell] = float(m[1])
            else: cap[cell] += float(m[1])

def cells(stat):
    """(input capacitance, clock capacitance) of a mapped module, fF"""
    data = clock = 0.0
    for line in open(stat):
        m = re.match(r"\s+(\d+)\s+[\d.eE+]+\s+(\w+)\s*$", line)
        if m and m[2] in cap:
            data += int(m[1]) * cap[m[2]]; clock += int(m[1]) * clk.get(m[2], 0.0)
    return data, clock

arith = json.load(open("out/arith.json")) if os.path.exists("out/arith.json") else {}
def one(name):
    t = collections.Counter(); path = {}; ras = 0.0
    for k, x in json.load(open(f"out/{name}.json")).items():
        area = x["area"] or 0.0
        d, c = cells(f"out/{name}_{k}.stat") if x["area"] else (0.0, 0.0)
        ps = x["delay_ps"] or 0.0
        for b, n in x["big"].items():
            area += arith[b]["area"] * n; d += cells("out/ar_" + b.replace(" ", "_") + ".stat")[0] * n
            ps = max(ps, arith[b]["delay_ps"])
            if b.startswith("div 96"): t["div96"] += n; t["div96_um2"] += arith[b]["area"] * n
        t["cell_um2"] += area * x["n"]; t["pin_fF"] += d * x["n"]; t["clk_fF"] += c * x["n"]
        for _, size, width, rd, wr in x["mems"]:
            t["regfile_bits" if wr > 1 or rd > 4 else "sram_bits"] += size * width * x["n"]
        base = re.sub(r"(_\d+)+$", "", k)
        path[base] = max(path.get(base, 0.0), ps)
    return t, path

dies, paths = {}, {}
for name in ("omni", "gfx", "boner"):
    if os.path.exists(f"out/{name}.json"): dies[name], paths[name] = one(name)
if "boner" in dies:                                   # BriansOmnibus's built-in accelerator is mapped on its own
    dies["omni"] += dies.pop("boner"); paths["omni"].update(paths.pop("boner"))

COPIES = dict(gen_die=2, gen_cores=0, gen_q=4, gen_in=5, gen_l=8, gen_div=4, gen_cluster_cores=4)
def activity(f):
    """Mean toggles per signal bit per cycle in each kind of die, over the 20000 cycles of a coverage file.
    Verilator adds up the copies of a block, written [*], so a line counts for that many signals."""
    n, hits = collections.Counter(), collections.Counter()
    for line in open(f, errors="replace"):
        where = line.split("\x01h\x02")[-1]
        die = "omni" if ".u_cpu" in where else "gfx" if ".u_gfx" in where else None
        if line.startswith("C ") and die:
            k = 1
            for g in re.findall(r"(\w+)\[\*\]", where):
                k *= COPIES[g] or (4 if die == "omni" else 8)
            n[die] += k; hits[die] += int(line.rsplit(None, 1)[1])
    return {d: hits[d] / n[d] / 20000 for d in n}

P = paths
res = dict(
    dies={k: dict(cell_um2=round(d["cell_um2"]), sram_bits=d["sram_bits"], regfile_bits=d["regfile_bits"],
                  pin_cap_f=d["pin_fF"] * 1e-15, clock_pin_f=d["clk_fF"] * 1e-15) for k, d in dies.items()},
    paths_ps={"BWGFGPU rasteriser": P["gfx"]["tile_rasterizer"], "BWGFGPU shader core": P["gfx"]["bwgf_shader_core"],
              "BWGFGPU ray tracing unit": P["gfx"]["bvh_rt_unit"], "BriansOmnibus vector unit": P["omni"]["omnibus_vector_unit"],
              "BriansOmnibus floating point": P["omni"]["omnibus_fpu"], "BriansOmnibus core": P["omni"]["omnibus_rv64_cpu"],
              "BriansOmnibus interrupt controller": P["omni"]["omnibus_plic"],
              "Links between dies": max(P["omni"]["pkg_router"], P["omni"]["pkg_fifo"], P["omni"]["chip_fabric"])},
    all_paths_ps={d: dict(sorted(p.items(), key=lambda kv: -kv[1])[:8]) for d, p in P.items()},
    raster_dividers=dies["gfx"]["div96"], raster_share=dies["gfx"]["div96_um2"] / dies["gfx"]["cell_um2"], activity=[])
if os.path.exists("cov_gfx.dat"):
    c, g = activity("cov_cpu.dat"), activity("cov_gfx.dat")
    print(c, g)
    res["activity"] = [["omni", "copying blocks, running NAND jobs", c["omni"]],
                       ["omni", "driving a GPU", g["omni"]],
                       ["gfx", "idle", c["gfx"]],
                       ["gfx", "drawing", g["gfx"]]]
json.dump(res, open(OUT, "w"), indent=1)
print(json.dumps(res, indent=1))
