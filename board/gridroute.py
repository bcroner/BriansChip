#!/usr/bin/env python3
"""Route the signals of a generated board with router.c (a 0.1 mm grid router).

    gridroute.py board.kicad_pcb [wide-net-regex]

Needs board.drc.txt from a design-rule check of the unrouted board (to know which supply pads the
planes did not reach) and stitch.json beside the board. Writes the tracks into the board.

What it does not do: match lengths, keep the two halves of a differential pair together, or control
impedance. It connects every net at the board's minimum track and gap.
"""
import json, math, os, re, subprocess, sys
import numpy as np
import pcbnew

TO = pcbnew.ToMM
CELL = 0.1
GROW = 0.16            # clearance 0.1 + half a 0.1 track + margin
VGROW = 0.335          # clearance 0.1 + half a 0.45 via + margin
HERE = os.path.dirname(os.path.abspath(__file__))


def xy(p):
    return (TO(p.x), TO(p.y))


class UF:
    def __init__(self):
        self.p = {}

    def find(self, a):
        self.p.setdefault(a, a)
        while self.p[a] != a:
            self.p[a] = self.p[self.p[a]]; a = self.p[a]
        return a

    def union(self, a, b):
        self.p[self.find(a)] = self.find(b)


def pad_box(p):
    bb = p.GetBoundingBox()
    return (TO(bb.GetLeft()), TO(bb.GetTop()), TO(bb.GetRight()), TO(bb.GetBottom()))


def clusters(b):
    """Groups of pads, tracks and vias of one net that already touch each other."""
    uf, items, grid = UF(), {}, {}
    for f in b.GetFootprints():
        for p in f.Pads():
            if not p.GetNetname():
                continue
            k = ("P", f.GetReference(), p.GetNumber(), len(items)); items[k] = p; uf.find(k)
            box = pad_box(p)
            tht = p.GetAttribute() == pcbnew.PAD_ATTRIB_PTH
            lay = None if tht else (pcbnew.B_Cu if p.IsOnLayer(pcbnew.B_Cu) else pcbnew.F_Cu)
            for i in range(int(box[0] // 2), int(box[2] // 2) + 1):
                for j in range(int(box[1] // 2), int(box[3] // 2) + 1):
                    grid.setdefault((i, j), []).append((box, lay, p.GetNetname(), k))

    def pad_at(x, y, layer, net):
        for box, lay, n, k in grid.get((int(x // 2), int(y // 2)), ()):
            if n == net and box[0] - 1e-3 <= x <= box[2] + 1e-3 and box[1] - 1e-3 <= y <= box[3] + 1e-3 \
                    and (lay is None or layer is None or lay == layer):
                yield k
    pts = {}
    for t in b.GetTracks():
        net = t.GetNetname()
        if not net:
            continue
        k = ("T", len(items)); items[k] = t; uf.find(k)
        if t.Type() == pcbnew.PCB_VIA_T:
            ends, layer = [xy(t.GetPosition())], None
        else:
            ends, layer = [xy(t.GetStart()), xy(t.GetEnd())], t.GetLayer()
        for x, y in ends:
            for pk in pad_at(x, y, layer, net):
                uf.union(k, pk)
            for lk in ((layer,) if layer is not None else (None,)):
                for key in ((net, round(x, 3), round(y, 3), lk), (net, round(x, 3), round(y, 3), None)):
                    if key in pts:
                        uf.union(k, pts[key])
            pts[(net, round(x, 3), round(y, 3), layer)] = k
    groups = {}
    for k in items:
        groups.setdefault(uf.find(k), []).append(k)
    return items, groups, uf


def unconnected(path, plane_nets):
    t = open(path.replace(".kicad_pcb", ".drc.txt")).read().split("** Found")[2]
    out = []
    for m in re.finditer(r"\[unconnected_items\].*?\n.*?\n\s*@\(([\d.]+) mm, ([\d.]+) mm\): (.*?)\n\s*@\(([\d.]+) mm, ([\d.]+) mm\): (.*?)\n", t):
        net = re.search(r"\[([^\]]+)\]", m.group(3)).group(1)
        if net in plane_nets:
            out.append((net, (float(m.group(1)), float(m.group(2)), m.group(3)), (float(m.group(4)), float(m.group(5)), m.group(6))))
    return out


def locate(items, net, x, y, text):
    m = re.match(r"(?:PTH pad|Pad) (\S+) \[.*?\] of (\S+)", text)
    if m:
        for k in items:
            if k[0] == "P" and k[1] == m.group(2) and k[2] == m.group(1):
                return k
    best = None
    for k, it in items.items():
        if k[0] != "T" or it.GetNetname() != net:
            continue
        if it.Type() == pcbnew.PCB_VIA_T:
            d = math.dist(xy(it.GetPosition()), (x, y))
        else:
            (x1, y1), (x2, y2) = xy(it.GetStart()), xy(it.GetEnd())
            L = (x2 - x1) ** 2 + (y2 - y1) ** 2
            u = 0 if L == 0 else max(0, min(1, ((x - x1) * (x2 - x1) + (y - y1) * (y2 - y1)) / L))
            d = math.dist((x1 + u * (x2 - x1), y1 + u * (y2 - y1)), (x, y))
        if best is None or d < best[0]:
            best = (d, k)
    assert best and best[0] < 0.5, (net, x, y, text, best)
    return best[1]


def export(path, wide_re, work):
    plane_nets = set(json.load(open(os.path.join(os.path.dirname(path), "stitch.json")))["plane_nets"])
    b = pcbnew.LoadBoard(path)
    bb = b.GetBoardEdgesBoundingBox()
    ox, oy = TO(bb.GetLeft()), TO(bb.GetTop())
    W, H = int(round(TO(bb.GetWidth()) / CELL)) + 1, int(round(TO(bb.GetHeight()) / CELL)) + 1
    layers = [l for l in b.GetEnabledLayers().CuStack() if b.GetLayerType(l) == pcbnew.LT_SIGNAL]
    L = len(layers); lix = {l: i for i, l in enumerate(layers)}
    assert layers[0] == pcbnew.F_Cu and layers[-1] == pcbnew.B_Cu
    items, groups, uf = clusters(b)

    # ---- what to route: every signal net, and the supply pads the planes did not reach
    route = []                                            # (name, real net, wide, [cluster roots])
    bynet = {}
    for root, ks in groups.items():
        net = items[ks[0]].GetNetname()
        if net not in plane_nets:
            bynet.setdefault(net, []).append(root)
    rep = open(path.replace(".kicad_pcb", ".drc.txt")).read().split("** Found")[2]
    open_nets = set(re.findall(r"\[unconnected_items\].*?\n.*?\n\s*@\([^)]*\): [^\[]*\[([^\]]+)\]", rep))
    for net, roots in sorted(bynet.items()):
        # only what the design-rule check says is open; its list stops at 499, so a full list means "everything"
        if len(roots) > 1 and (net in open_nets or rep.count("[unconnected_items]") >= 499):
            route.append((net, net, bool(wide_re.match(net)), roots))
    join = UF(); real = {}
    for net, a, c in unconnected(path, plane_nets):
        ra, rc = (uf.find(locate(items, net, x, y, text)) for x, y, text in (a, c))
        join.union(ra, rc); real[ra] = real[rc] = net
    sets = {}
    for r in real:
        sets.setdefault(join.find(r), []).append(r)
    for i, (j, roots) in enumerate(sorted(sets.items(), key=str)):
        route.append((f"(join {i})", real[roots[0]], True, roots))
    owner = {}                                            # cluster root -> net id (1-based)
    for n, (_, _, _, roots) in enumerate(route):
        for r in roots:
            owner[r] = n + 1

    # ---- fixed copper, grown by the clearance
    keep = np.zeros((H, W), np.uint8)
    comp_pts = {}
    def raster(GROW, first):
        """All fixed copper grown by GROW; on the first call also the points where each net can be joined."""
        fix = np.zeros((L, H, W), np.int32)

        def window(x0, y0, x1, y1):
            i0, j0 = max(0, int(math.floor((x0 - ox) / CELL))), max(0, int(math.floor((y0 - oy) / CELL)))
            i1, j1 = min(W - 1, int(math.ceil((x1 - ox) / CELL))), min(H - 1, int(math.ceil((y1 - oy) / CELL)))
            if i1 < i0 or j1 < j0:
                return None
            X = ox + CELL * np.arange(i0, i1 + 1)[None, :]; Y = oy + CELL * np.arange(j0, j1 + 1)[:, None]
            return i0, j0, i1, j1, X, Y

        def put(ls, win, mask, nid):
            i0, j0, i1, j1 = win[:4]
            for l in ls:
                cur = fix[l, j0:j1 + 1, i0:i1 + 1]
                cur[...] = np.where(mask, np.where((cur == 0) | (cur == nid), nid, -1) if nid > 0 else -1, cur)

        def disc(ls, x, y, r, nid):
            w = window(x - r, y - r, x + r, y + r)
            if w:
                put(ls, w, (w[4] - x) ** 2 + (w[5] - y) ** 2 <= r * r, nid)

        def hole(x, y, drill):
            r = drill / 2 + 0.45
            w = window(x - r, y - r, x + r, y + r)
            if w:
                keep[w[1]:w[3] + 1, w[0]:w[2] + 1] |= ((w[4] - x) ** 2 + (w[5] - y) ** 2 <= r * r).astype(np.uint8)

        every = list(range(L))
        fix[:, :4, :] = -1; fix[:, -4:, :] = -1; fix[:, :, :4] = -1; fix[:, :, -4:] = -1       # board edge
        for k, it in items.items():
            nid = owner.get(uf.find(k), -1)
            pts = comp_pts.setdefault(uf.find(k), []) if nid > 0 and first else None
            if k[0] == "P":
                x, y = xy(it.GetPosition()); box = pad_box(it)
                tht = it.GetAttribute() == pcbnew.PAD_ATTRIB_PTH
                ls = every if tht else [lix[pcbnew.B_Cu if it.IsOnLayer(pcbnew.B_Cu) else pcbnew.F_Cu]]
                rnd = it.GetShape() == pcbnew.PAD_SHAPE_CIRCLE
                if rnd:
                    disc(ls, x, y, TO(it.GetSize().x) / 2 + GROW, nid)
                else:
                    w = window(box[0] - GROW, box[1] - GROW, box[2] + GROW, box[3] + GROW)
                    if w:
                        put(ls, w, (w[4] >= box[0] - GROW) & (w[4] <= box[2] + GROW) & (w[5] >= box[1] - GROW) & (w[5] <= box[3] + GROW), nid)
                if tht:
                    hole(x, y, TO(it.GetDrillSize().x))
                if pts is not None:
                    mask = (1 << L) - 1 if tht else 1 << ls[0]
                    ci, cj = int(round((x - ox) / CELL)), int(round((y - oy) / CELL))
                    pts.insert(0, (mask, ci, cj))
                    s = 0.04
                    for i in range(int(math.ceil((box[0] + s - ox) / CELL - 1e-6)), int(math.floor((box[2] - s - ox) / CELL + 1e-6)) + 1):
                        for j in range(int(math.ceil((box[1] + s - oy) / CELL - 1e-6)), int(math.floor((box[3] - s - oy) / CELL + 1e-6)) + 1):
                            px, py = ox + i * CELL, oy + j * CELL
                            if rnd and (px - x) ** 2 + (py - y) ** 2 > (TO(it.GetSize().x) / 2 - s) ** 2:
                                continue
                            if not rnd and it.GetShape() != pcbnew.PAD_SHAPE_RECT and not all(
                                    it.HitTest(pcbnew.VECTOR2I(pcbnew.FromMM(px + ax), pcbnew.FromMM(py + ay)), 0)
                                    for ax, ay in ((s, s), (s, -s), (-s, s), (-s, -s))):
                                continue                                   # in the box but off the copper (oval, rounded corner)
                            if (i, j) != (ci, cj):
                                pts.append((mask, i, j))
            elif it.Type() == pcbnew.PCB_VIA_T:
                x, y = xy(it.GetPosition())
                disc(every, x, y, TO(it.GetWidth()) / 2 + GROW, nid)
                hole(x, y, TO(it.GetDrill()))
                if pts is not None and abs(x / CELL - round(x / CELL)) < 1e-3 and abs(y / CELL - round(y / CELL)) < 1e-3:
                    pts.append(((1 << L) - 1, int(round((x - ox) / CELL)), int(round((y - oy) / CELL))))
            else:
                if it.GetLayer() not in lix:
                    continue
                (x1, y1), (x2, y2) = xy(it.GetStart()), xy(it.GetEnd()); r = TO(it.GetWidth()) / 2 + GROW
                w = window(min(x1, x2) - r, min(y1, y2) - r, max(x1, x2) + r, max(y1, y2) + r)
                if w:
                    LL = (x2 - x1) ** 2 + (y2 - y1) ** 2
                    u = np.clip(((w[4] - x1) * (x2 - x1) + (w[5] - y1) * (y2 - y1)) / LL, 0, 1) if LL else 0
                    put([lix[it.GetLayer()]], w, (w[4] - x1 - u * (x2 - x1)) ** 2 + (w[5] - y1 - u * (y2 - y1)) ** 2 <= r * r, nid)
                if pts is not None:
                    for x, y in ((x1, y1), (x2, y2)):
                        if abs(x / CELL - round(x / CELL)) < 1e-3 and abs(y / CELL - round(y / CELL)) < 1e-3:
                            pts.append((1 << lix[it.GetLayer()], int(round((x - ox) / CELL)), int(round((y - oy) / CELL))))
        for f in b.GetFootprints():                           # pads without a net, and holes that are not plated
            for p in f.Pads():
                if p.GetNetname():
                    continue
                box = pad_box(p); x, y = xy(p.GetPosition())
                through = p.GetAttribute() in (pcbnew.PAD_ATTRIB_PTH, pcbnew.PAD_ATTRIB_NPTH)
                ls = every if through else [lix[pcbnew.B_Cu if p.IsOnLayer(pcbnew.B_Cu) else pcbnew.F_Cu]]
                g = GROW + (0.15 if p.GetAttribute() == pcbnew.PAD_ATTRIB_NPTH else 0)
                w = window(box[0] - g, box[1] - g, box[2] + g, box[3] + g)
                if w:
                    put(ls, w, np.ones((w[3] - w[1] + 1, w[2] - w[0] + 1), bool), -1)
                if through:
                    hole(x, y, TO(p.GetDrillSize().x))

        return fix

    fixed, viafixed = raster(GROW, True), raster(VGROW, False)
    os.makedirs(work, exist_ok=True)
    fixed.tofile(f"{work}/fixed.bin"); viafixed.tofile(f"{work}/viafixed.bin"); keep.tofile(f"{work}/viakeep.bin")
    with open(f"{work}/problem.txt", "w") as f:
        f.write(f"{W} {H} {L} {len(route)}\n")
        for n, (name, rnet, wide, roots) in enumerate(route):
            f.write(f"{n + 1} {int(wide)} {len(roots)}\n")
            for r in roots:
                pts = comp_pts[r]
                f.write(f"{len(pts)}\n" + "".join(f"{m} {i} {j}\n" for m, i, j in pts))
    json.dump({"route": [(n, r, w) for n, r, w, _ in route], "origin": [ox, oy], "layers": [int(l) for l in layers]},
              open(f"{work}/problem.json", "w"))
    print(f"{len(route)} nets to route ({sum(len(r[3]) - 1 for r in route)} connections), grid {W} x {H} x {L}")


def apply(path, work, width=0.1, wide_width=0.3):
    meta = json.load(open(f"{work}/problem.json"))
    b = pcbnew.LoadBoard(path); ox, oy = meta["origin"]; MM = pcbnew.FromMM
    P = lambda i, j: pcbnew.VECTOR2I(MM(ox + i * CELL), MM(oy + j * CELL))
    nt = nv = 0; failed = []; narrow = set()
    for line in open(f"{work}/routes.txt"):
        a = line.split(); name, rnet, wide = meta["route"][int(a[1]) - 1]
        if a[0] == "F":
            failed.append((name, rnet, int(a[2]))); continue
        if a[0] == "N":
            narrow.add(a[1]); continue                   # a supply net that only fits at the normal width
        ni = b.FindNet(rnet); assert ni, rnet
        if a[0] == "V":
            v = pcbnew.PCB_VIA(b); v.SetPosition(P(int(a[2]), int(a[3]))); v.SetDrill(MM(0.2)); v.SetWidth(MM(0.45))
            v.SetViaType(pcbnew.VIATYPE_THROUGH); v.SetLayerPair(pcbnew.F_Cu, pcbnew.B_Cu); v.SetNet(ni); b.Add(v); nv += 1
        else:
            s = pcbnew.PCB_TRACK(b); s.SetStart(P(int(a[3]), int(a[4]))); s.SetEnd(P(int(a[5]), int(a[6])))
            s.SetWidth(MM(wide_width if wide and a[1] not in narrow else width)); s.SetLayer(meta["layers"][int(a[2])]); s.SetNet(ni); b.Add(s); nt += 1
    pcbnew.SaveBoard(path, b)
    json.dump({"tracks": nt, "vias": nv, "failed": failed, "nets": len(meta["route"]),
               "narrowed": sorted(meta["route"][int(i) - 1][1] for i in narrow)}, open(f"{work}/result.json", "w"))
    print(f"{nt} tracks and {nv} vias added; {len(failed)} of {len(meta['route'])} nets not routed: {[f[0] for f in failed][:12]}")


def cleanup(path):
    """Remove fan-out vias the router did not use (the design-rule check lists them as dangling).
    The stub stays: the route may run on through it on the same layer."""
    t = open(path.replace(".kicad_pcb", ".drc.txt")).read()
    spots = {(round(float(x), 3), round(float(y), 3)) for x, y in
             re.findall(r"\[via_dangling\].*?\n.*?\n\s*@\(([\d.]+) mm, ([\d.]+) mm\): Via", t)}
    b = pcbnew.LoadBoard(path); n = 0
    key = lambda p: (round(TO(p.x), 3), round(TO(p.y), 3))
    tracks = list(b.GetTracks())                         # listed once: the list cannot be read again after a removal
    for tr in tracks:
        if tr.Type() == pcbnew.PCB_VIA_T:
            if key(tr.GetPosition()) in spots:
                b.Remove(tr); n += 1
    ends = {(round(float(x), 3), round(float(y), 3)) for x, y in
            re.findall(r"\[track_dangling\].*?\n.*?\n\s*@\(([\d.]+) mm, ([\d.]+) mm\): Track", t)}
    m = 0
    for tr in tracks:                                    # stubs left over from a via removed on an earlier call
        if tr.Type() != pcbnew.PCB_VIA_T and tr.GetLength() < pcbnew.FromMM(1.0) and \
                (key(tr.GetStart()) in ends or key(tr.GetEnd()) in ends):
            b.Remove(tr); m += 1
    pcbnew.SaveBoard(path, b)
    print(f"{n} unused fan-out vias and {m} loose stubs removed")


def main(path, wide=r"^$", rounds="30"):
    work = path.replace(".kicad_pcb", ".route")
    export(path, re.compile(wide), work)
    exe = os.path.join(HERE, "router")
    if not os.path.exists(exe) or os.path.getmtime(exe) < os.path.getmtime(exe + ".c"):
        subprocess.run(["gcc", "-O2", "-o", exe, exe + ".c"], check=True)
    if os.path.exists(f"{work}/routes.txt"):
        os.remove(f"{work}/routes.txt")
    subprocess.run([exe, f"{work}/problem.txt", f"{work}/fixed.bin", f"{work}/viafixed.bin", f"{work}/viakeep.bin", f"{work}/routes.txt", rounds])
    apply(path, work)


if __name__ == "__main__":
    if sys.argv[1] == "cleanup":
        cleanup(sys.argv[2])
    else:
        main(*sys.argv[1:])
