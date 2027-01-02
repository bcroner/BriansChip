#!/usr/bin/env python3
"""Ball maps of the two BriansChip packages (low-power tier). The one place they are defined.

  python3 board/pinout.py        checks both maps and writes
      board/out/pkg1_balls.csv, pkg2_balls.csv      ball, net, kind, side
      board/lib/BriansPackages.pretty/*.kicad_mod   KiCad footprint (one, both packages use it)
      docs/PINOUT.md                                the summary tables

Both packages are 45 x 45 mm BGAs, 42 x 42 balls at 1.0 mm (1,764 balls), memory inside the
package. The outer four rows carry signals, on the side that faces what they connect to; the
rows inside are power and ground. Differential pairs sit side by side with a ground column
between pairs. Package 1's east side and package 2's west side are mirror images, so with the
packages side by side every lane of the package link is a straight line.
"""
import csv, os, sys

N, PITCH, BODY = 42, 1.0, 45.0
PAD = 0.5                       # NSMD land for a 0.6 mm ball
SIG_ROWS = 4                    # signal rows on each side
AUX_ROWS = 2                    # rings of memory / PHY / I/O supply balls inside them
BALL_A = 0.5                    # amps per power ball used for the checks (conservative)
LETTERS = "ABCDEFGHJKLMNPRTUVWY"
ROWS = (list(LETTERS) + ["A" + c for c in LETTERS] + ["B" + c for c in LETTERS])[:N]


def ball(r, c):
    return f"{ROWS[r]}{c + 1}"


def xy(r, c):
    return ((c - (N - 1) / 2) * PITCH, (r - (N - 1) / 2) * PITCH)


def side_pos(side, i, d):
    """Grid (row, col) of position i (0..33) along a side, d rows in from the edge."""
    k = SIG_ROWS + i
    return {"N": (d, k), "S": (N - 1 - d, k), "W": (k, d), "E": (k, N - 1 - d)}[side]


def pairs(prefix, names):
    return [(f"{prefix}{n}_P", f"{prefix}{n}_N") for n in names]


def nvme(i):
    p = f"NVME{i}_"
    return {"pairs": pairs(p, [f"TX{k}" for k in range(4)] + [f"RX{k}" for k in range(4)] + ["REFCLK"]),
            "single": [p + "PERST_N", p + "CLKREQ_N"]}


def plink(swap):
    tx, rx = ("RX", "TX") if swap else ("TX", "RX")
    ps = []
    for k in range(8):
        ps += pairs("PLINK_", [f"{tx}{k}", f"{rx}{k}"])
    return {"pairs": ps + pairs("PLINK_", ["REFCLK"]), "single": ["PLINK_PERST_N", "PLINK_CLKREQ_N"]}


def usb3(i):
    return pairs(f"USB{i}_", ["D", "SSTX", "SSRX"])


def pex(i):
    p = f"PEX{i}_"
    return {"pairs": pairs(p, ["TX", "RX", "REFCLK"]), "single": [p + "PERST_N", p + "CLKREQ_N", p + "WAKE_N"]}


def hdmi(i):
    p = f"HDMI{i}_"
    return {"pairs": pairs(p, ["D0", "D1", "D2", "CK"]), "single": [p + "SCL", p + "SDA", p + "HPD", p + "CEC"]}


def merge(*gs):
    out = {"pairs": [], "single": []}
    for g in gs:
        if isinstance(g, dict):
            out["pairs"] += g["pairs"]; out["single"] += g["single"]
        else:
            out["pairs"] += g
    return out


P1_RAILS = ["CPU", "AGI", "SC", "ARCH"]       # die 0..3, BriansBonerCores' numbering
P2_RAILS = ["OMNI0", "OMNI1", "GPU0", "GPU1"] # die 4..7


def vsns(rails):
    return pairs("VSNS_", rails)


PKG1 = {
    "name": "BBC-P1", "title": "Package 1: BriansRISCV-256, BriansAGIOptimizer, BriansSupercompute, BriansArch",
    "core": P1_RAILS,
    "south": [("VDD_3V3", 8), ("VDD_AON_0V9", 2), ("VDD_1V8_AON", 2)],
    "sides": {
        "N": merge(nvme(0), usb3(0), usb3(1), usb3(2), usb3(3), pairs("USB4_", ["D"]), pairs("USB5_", ["D"]),
                   {"pairs": [], "single": ["USB_PWREN0", "USB_PWREN1", "USB_OC0_N", "USB_OC1_N",
                    "RGMII_TXC", "RGMII_TX_CTL", "RGMII_TXD0", "RGMII_TXD1", "RGMII_TXD2", "RGMII_TXD3",
                    "RGMII_RXC", "RGMII_RX_CTL", "RGMII_RXD0", "RGMII_RXD1", "RGMII_RXD2", "RGMII_RXD3",
                    "MDC", "MDIO", "PHY_RST_N", "PHY_INT_N"]}),
        "W": merge(nvme(2), pex(0), pex(1), pairs("SYS_", ["CLK"])),
        "E": merge(plink(False), vsns(P1_RAILS), nvme(3),
                   {"pairs": [], "single": [f"RAIL_EN{i}" for i in range(8)] + [f"RAIL_PG{i}" for i in range(8)]
                    + ["AUX_EN", "AUX_PG", "P2_POR_N"]}),
        "S": merge(nvme(1), {"pairs": [], "single":
              ["QSPI_CS_N", "QSPI_CLK", "QSPI_IO0", "QSPI_IO1", "QSPI_IO2", "QSPI_IO3",
               "UART0_TX", "UART0_RX", "UART1_TX", "UART1_RX",
               "JTAG_TCK", "JTAG_TMS", "JTAG_TDI", "JTAG_TDO", "JTAG_TRST_N",
               "I2C0_SCL", "I2C0_SDA", "I2C1_SCL", "I2C1_SDA",
               "I2S_BCLK", "I2S_LRCLK", "I2S_DOUT", "I2S_DIN", "I2S_MCLK"]
              + [f"GPIO{i}" for i in range(16)]
              + ["POR_N", "PWR_OK", "PWRBTN_N", "PS_ON", "SLP_N", "PROCHOT_N", "THERMTRIP_N",
                 "FAN_PWM0", "FAN_PWM1", "FAN_TACH0", "FAN_TACH1", "LED_PWR", "LED_ACT", "CLK_32K_OUT"]}),
    },
}

# Balls on the 3.3 V I/O supply; every other signal is 1.8 V (the always-on ones from VDD_1V8_AON).
IO_3V3 = ("QSPI_", "USB_PWREN", "USB_OC", "FAN_", "LED_", "CLK_32K_OUT", "_PERST_N", "_CLKREQ_N", "_WAKE_N")
IO_AON = ("RAIL_EN", "RAIL_PG", "AUX_EN", "AUX_PG", "POR_N", "PWR_OK", "PWRBTN_N", "PS_ON", "SLP_N", "P2_POR_N")

PKG2 = {
    "name": "BBC-P2", "title": "Package 2: BriansOmnibus 0 and 1, BWGFGPU 0 and 1",
    "core": P2_RAILS,
    "south": [("VDD_3V3", 12)],
    "sides": {
        "W": merge(plink(True), vsns(P2_RAILS)),
        "N": merge(hdmi(0), hdmi(1)),
        "E": {"pairs": [], "single": []},           # kept free for a panel interface (eDP or DSI)
        "S": merge(pairs("SYS_", ["CLK"]), {"pairs": [], "single":
              ["JTAG_TCK", "JTAG_TMS", "JTAG_TDI", "JTAG_TDO", "JTAG_TRST_N", "UART0_TX", "UART0_RX",
               "I2C0_SCL", "I2C0_SDA"] + [f"GPIO{i}" for i in range(8)] + ["POR_N", "PROCHOT_N", "THERMTRIP_N"]}),
    },
}


def build(pkg):
    """-> {ball: (net, kind, side)}; kind is pair, single, core, aux or gnd."""
    m = {}
    for side, g in pkg["sides"].items():
        slots_p, slots_s = [], []
        ntrip_p = -(-len(g["pairs"]) // SIG_ROWS)            # column triples taken by pairs
        for t in range(34 // 3):
            base = 3 * t
            for d in range(SIG_ROWS):
                if t < ntrip_p:
                    slots_p.append((side_pos(side, base + 1, d), side_pos(side, base + 2, d)))
                else:
                    slots_s += [side_pos(side, base + 1, d), side_pos(side, base + 2, d)]
        assert len(g["pairs"]) <= len(slots_p), (pkg["name"], side, "pairs")
        assert len(g["single"]) <= len(slots_s), (pkg["name"], side, "singles", len(g["single"]), len(slots_s))
        for (p, n), (bp, bn) in zip(g["pairs"], slots_p):
            m[ball(*bp)] = (p, "pair", side); m[ball(*bn)] = (n, "pair", side)
        for s, b in zip(g["single"], slots_s):
            m[ball(*b)] = (s, "single", side)
    # supply rings, every other ball ground. Each supply keeps to a band a board can feed with one
    # plain copper shape: memory along the north and south, and on the west and east the I/O
    # supplies in three horizontal stripes that run under both packages.
    lo, hi = SIG_ROWS, N - 1 - SIG_ROWS
    south = iter([n for n, k in pkg["south"] for _ in range(k)])
    for d in range(AUX_ROWS):
        for c in range(lo, hi + 1):
            for r, src in ((lo + d, None), (hi - d, south)):
                if (r + c) % 2:
                    m[ball(r, c)] = ((next(src, None) if src else None) or "VDD_MEM_1V05", "aux", "")
                else:
                    m[ball(r, c)] = ("GND", "gnd", "")
    assert next(south, None) is None
    for r in range(lo + AUX_ROWS, hi - AUX_ROWS + 1):
        net = "VDDQ_0V5" if r < 15 else "VDD_1V8" if r < 27 else "VDD_PHY_0V9"
        for d in range(AUX_ROWS):
            for c in (lo + d, hi - d):
                m[ball(r, c)] = (net, "aux", "") if (r + c) % 2 else ("GND", "gnd", "")
    lo, hi = SIG_ROWS + AUX_ROWS, N - 1 - SIG_ROWS - AUX_ROWS
    mid = (lo + hi + 1) // 2
    for r in range(lo, hi + 1):
        for c in range(lo, hi + 1):
            q = (0 if r < mid else 2) + (0 if c < mid else 1)      # NW NE SW SE
            m[ball(r, c)] = (f"VDD_{pkg['core'][q]}", "core", "") if (r + c) % 2 == 0 else ("GND", "gnd", "")
    for r in range(N):
        for c in range(N):
            m.setdefault(ball(r, c), ("GND", "gnd", ""))
    return m


def check(pkg, m, amps):
    assert len(m) == N * N
    sig = [v[0] for v in m.values() if v[1] in ("pair", "single")]
    assert len(sig) == len(set(sig)), "a signal is on two balls"
    pos = {v[0]: k for k, v in m.items() if v[1] == "pair"}
    rc = {ball(r, c): (r, c) for r in range(N) for c in range(N)}
    for n, b in pos.items():
        if n.endswith("_P"):
            (r1, c1), (r2, c2) = rc[b], rc[pos[n[:-2] + "_N"]]
            assert abs(r1 - r2) + abs(c1 - c2) == 1, ("pair not adjacent", n)
    counts = {}
    for net, kind, _ in m.values():
        counts[net if kind in ("core", "aux", "gnd") else kind] = counts.get(net if kind in ("core", "aux", "gnd") else kind, 0) + 1
    for rail, a in amps.items():
        assert counts[rail] * BALL_A >= a, (pkg["name"], rail, counts[rail], a)
    return counts


def write_csv(pkg, m, path):
    with open(path, "w", newline="") as f:
        w = csv.writer(f); w.writerow(["ball", "net", "kind", "side", "x_mm", "y_mm"])
        for r in range(N):
            for c in range(N):
                b = ball(r, c); x, y = xy(r, c)
                w.writerow([b, *m[b], f"{x:.2f}", f"{y:.2f}"])


FP_NAME = "BBC_BGA-1764_45x45mm_Layout42x42_P1.0mm"


def write_footprint(path):
    h = BODY / 2
    o = [f'(footprint "{FP_NAME}" (version 20221018) (generator "pinout.py") (layer "F.Cu")',
         '  (descr "BriansChip package, 1764 balls, 42x42, 1.0 mm pitch, 45 x 45 mm body; generated by board/pinout.py")',
         '  (attr smd)',
         f'  (fp_text reference "REF**" (at 0 {-h - 1.5:.2f}) (layer "F.SilkS") (effects (font (size 1 1) (thickness 0.15))))',
         f'  (fp_text value "{FP_NAME}" (at 0 {h + 1.5:.2f}) (layer "F.Fab") (effects (font (size 1 1) (thickness 0.15))))']
    for layer, e, w in (("F.Fab", h, 0.1), ("F.CrtYd", h + 0.5, 0.05), ("F.SilkS", h + 0.12, 0.12)):
        for (x1, y1, x2, y2) in ((-e, -e, e, -e), (e, -e, e, e), (e, e, -e, e), (-e, e, -e, -e)):
            if layer == "F.SilkS" and (x1, y1) == (-e, -e):          # gap at ball A1
                x1 += 2.0
            if layer == "F.SilkS" and (x2, y2) == (-e, -e):
                y2 += 2.0
            o.append(f'  (fp_line (start {x1:.2f} {y1:.2f}) (end {x2:.2f} {y2:.2f}) (stroke (width {w}) (type solid)) (layer "{layer}"))')
    o.append(f'  (fp_circle (center {-h - 0.8:.2f} {-h - 0.8:.2f}) (end {-h - 0.5:.2f} {-h - 0.8:.2f}) (stroke (width 0.12) (type solid)) (fill solid) (layer "F.SilkS"))')
    for r in range(N):
        for c in range(N):
            x, y = xy(r, c)
            o.append(f'  (pad "{ball(r, c)}" smd circle (at {x:.2f} {y:.2f}) (size {PAD} {PAD}) (layers "F.Cu" "F.Paste" "F.Mask"))')
    o.append(")")
    open(path, "w").write("\n".join(o) + "\n")


# Peak current each rail's balls and board regulator must carry (docs/POWER_BUDGET.md)
AMPS1 = {"VDD_CPU": 20, "VDD_AGI": 20, "VDD_SC": 20, "VDD_ARCH": 20, "VDD_MEM_1V05": 7.5, "VDDQ_0V5": 4,
         "VDD_1V8": 1.5, "VDD_PHY_0V9": 4, "VDD_3V3": 0.5, "VDD_AON_0V9": 0.3, "VDD_1V8_AON": 0.1}
AMPS2 = {"VDD_OMNI0": 20, "VDD_OMNI1": 20, "VDD_GPU0": 20, "VDD_GPU1": 20, "VDD_MEM_1V05": 7.5, "VDDQ_0V5": 4,
         "VDD_1V8": 1.5, "VDD_PHY_0V9": 4, "VDD_3V3": 0.5}


def tables(pkg, m, counts, amps):
    o = [f"## {pkg['name']}", "", pkg["title"], "", "| Side | Differential pairs | Single-ended |", "|---|---|---|"]
    for side in "NESW":
        g = pkg["sides"].get(side, {"pairs": [], "single": []})
        groups = {}
        for p, _ in g["pairs"]:
            groups.setdefault(p.split("_")[0], 0); groups[p.split("_")[0]] += 1
        pp = ", ".join(f"{k} ({v})" for k, v in groups.items()) or "none"
        o.append(f"| {side} | {pp} | {len(g['single'])} |")
    o += ["", "| Supply | Balls | Carries at 0.5 A per ball | Needed at peak |", "|---|---|---|---|"]
    for rail, a in amps.items():
        o.append(f"| {rail} | {counts[rail]} | {counts[rail] * BALL_A:.0f} A | {a} A |")
    o.append(f"| GND | {counts['GND']} | | |")
    o += ["", f"Signals: {counts.get('pair', 0) // 2} pairs and {counts.get('single', 0)} single-ended, "
          f"{counts.get('pair', 0) + counts.get('single', 0)} balls.", ""]
    return o


def main():
    root = os.path.dirname(os.path.abspath(__file__))
    os.makedirs(f"{root}/out", exist_ok=True); os.makedirs(f"{root}/lib/BriansPackages.pretty", exist_ok=True)
    doc = ["# Package ball maps", "",
           "Generated by `board/pinout.py`; edit that file, not this one. The full maps are",
           "`board/out/pkg1_balls.csv` and `pkg2_balls.csv`.", "",
           f"Both packages: {BODY:.0f} x {BODY:.0f} mm BGA, {N} x {N} balls at {PITCH} mm, {N * N} balls, memory inside the package.",
           f"The outer {SIG_ROWS} rows are signals, the next {AUX_ROWS} the memory, PHY and I/O supplies, and the middle is",
           "one quadrant per die: its own core supply and ground, ball about. Unused signal positions are ground.", "",
           "Signals are 1.8 V, except these on the 3.3 V supply: " + ", ".join(f"`{x}*`" if x.endswith("_") else f"`*{x}`" if x.startswith("_") else f"`{x}*`" for x in IO_3V3) + ".",
           "These stay powered from `VDD_1V8_AON` while the rest of the package is off: " + ", ".join(f"`{x}*`" for x in IO_AON) + ".", ""]
    for pkg, amps, fn in ((PKG1, AMPS1, "pkg1_balls.csv"), (PKG2, AMPS2, "pkg2_balls.csv")):
        m = build(pkg); counts = check(pkg, m, amps)
        write_csv(pkg, m, f"{root}/out/{fn}")
        doc += tables(pkg, m, counts, amps)
        print(pkg["name"], {k: counts[k] for k in sorted(counts)})
    # the package link must be a mirror image
    m1, m2 = build(PKG1), build(PKG2)
    for r in range(N):
        for d in range(SIG_ROWS):
            a, b = m1[ball(r, N - 1 - d)], m2[ball(r, d)]
            if a[0].startswith("PLINK_") and a[1] == "pair":
                want = a[0].replace("_TX", "_?X").replace("_RX", "_TX").replace("_?X", "_RX")
                assert b[0] == want, (a, b)
    write_footprint(f"{root}/lib/BriansPackages.pretty/{FP_NAME}.kicad_mod")
    open(f"{root}/../docs/PINOUT.md", "w").write("\n".join(doc))
    print("ok")


if __name__ == "__main__":
    main()
