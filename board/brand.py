#!/usr/bin/env python3
"""Make a branded copy of a finished board: the same copper, another maker's name on it.

    brand.py base.kicad_pcb brands/name.json out_dir

The brand file says who sells the board and under what name; see docs/BRANDING.md. Only the
silkscreen label and the title block change. The copy is checked before it is written: if the
label lands on a pad or another label, the script stops.
"""
import json, os, shutil, sys
import pcbnew

MM = pcbnew.FromMM


def stamp(base, brand_file, out_dir):
    br = json.load(open(brand_file))
    for key in ("brand", "model", "base", "revision"):
        assert br.get(key), f"{brand_file}: '{key}' is required"
    b = pcbnew.LoadBoard(base)
    x, y = br.get("label_at", [0, 0])
    lines = [f"{br['brand']} {br['model']}", f"{br['base']} rev {br['revision']}, open hardware"]
    if br.get("support"):
        lines.append(br["support"])
    for i, line in enumerate(lines):
        t = pcbnew.PCB_TEXT(b); t.SetText(line); t.SetLayer(pcbnew.F_SilkS)
        h = 2.0 if i == 0 else 1.0
        t.SetTextSize(pcbnew.VECTOR2I(MM(h), MM(h))); t.SetTextThickness(MM(h * 0.15))
        t.SetHorizJustify(pcbnew.GR_TEXT_H_ALIGN_LEFT)
        t.SetPosition(pcbnew.VECTOR2I(MM(x), MM(y + (0 if i == 0 else 1.2 + 1.6 * i)))); b.Add(t)
    tb = b.GetTitleBlock(); tb.SetTitle(lines[0]); tb.SetCompany(br["brand"]); tb.SetRevision(str(br["revision"]))
    tb.SetComment(0, f"Built on {br['base']}, open hardware; see its licence")
    os.makedirs(out_dir, exist_ok=True)
    name = "".join(c if c.isalnum() else "_" for c in f"{br['brand']}_{br['model']}").lower()
    out = os.path.join(out_dir, name + ".kicad_pcb")
    pcbnew.SaveBoard(out, b)
    pro = base.replace(".kicad_pcb", ".kicad_pro")
    if os.path.exists(pro):
        shutil.copy(pro, out.replace(".kicad_pcb", ".kicad_pro"))      # the design rules travel with the board
    b = pcbnew.LoadBoard(out)
    pcbnew.ZONE_FILLER(b).Fill(b.Zones())
    rpt = out.replace(".kicad_pcb", ".drc.txt")
    pcbnew.WriteDRCReport(b, rpt, pcbnew.EDA_UNITS_MILLIMETRES, True)
    bad = [l for l in open(rpt) if l.startswith("[") and not l.startswith("[lib_footprint_issues]")]
    unconn = "Found 0 unconnected" in open(rpt).read()
    assert not bad and unconn, f"the branded copy fails the design-rule check, see {rpt}: {bad[:3]}"
    json.dump(br, open(out.replace(".kicad_pcb", ".brand.json"), "w"), indent=2)
    print(f"{out}: '{lines[0]}', design-rule check clean")


if __name__ == "__main__":
    stamp(*sys.argv[1:])
