"""Board toolkit: a netlist described in Python, written out as a KiCad schematic and board.

Pin numbers and footprints of bought parts come from KiCad's own symbol libraries, by pin
name, so a part cannot be wired to the wrong pad here. The two packages come from pinout.py.
Needs KiCad 7 (python3-pcbnew and the symbol and footprint libraries).
"""
import math, os, re, uuid
import pcbnew

SYMDIR = os.environ.get("KICAD_SYMBOL_DIR", "/usr/share/kicad/symbols")
FPDIR = os.environ.get("KICAD_FOOTPRINT_DIR", "/usr/share/kicad/footprints")
MM = pcbnew.FromMM


def sexpr(t):
    i, st, n = 0, [[]], len(t)
    while i < n:
        c = t[i]
        if c == "(":
            st.append([]); i += 1
        elif c == ")":
            x = st.pop(); st[-1].append(x); i += 1
        elif c == '"':
            j, s = i + 1, ""
            while t[j] != '"':
                if t[j] == "\\":
                    s += t[j + 1]; j += 2
                else:
                    s += t[j]; j += 1
            st[-1].append(s); i = j + 1
        elif c.isspace():
            i += 1
        else:
            j = i
            while j < n and not t[j].isspace() and t[j] not in "()":
                j += 1
            st[-1].append(t[i:j]); i = j
    return st[0]


def _find(n, k):
    return [x for x in n if isinstance(x, list) and x and x[0] == k]


_LIB = {}


def lib_symbol(lib, name):
    """-> (properties, [(pad number, pin name)]) of a KiCad library symbol."""
    if lib not in _LIB:
        _LIB[lib] = sexpr(open(f"{SYMDIR}/{lib}.kicad_sym").read())[0]
    L = _LIB[lib]
    s = [x for x in _find(L, "symbol") if x[1] == name][0]
    props = {p[1]: p[2] for p in _find(s, "property")}
    base = s
    ext = _find(s, "extends")
    if ext:
        base = [x for x in _find(L, "symbol") if x[1] == ext[0][1]][0]
        bp = {p[1]: p[2] for p in _find(base, "property")}; bp.update(props); props = bp
    pins = []
    for u in _find(base, "symbol"):
        for p in _find(u, "pin"):
            pins.append((_find(p, "number")[0][1], _find(p, "name")[0][1]))
    return props, pins


class Part:
    def __init__(self, ref, value, fp, pins, names, sym, desc=""):
        self.ref, self.value, self.fp, self.pins, self.names, self.sym, self.desc = ref, value, fp, pins, names, sym, desc
        self.pos = None          # (x, y, rotation, side)
        self.group = ""


class Design:
    def __init__(self, name):
        self.name, self.parts, self.count, self.nc = name, {}, {}, 0
        self.group = ""

    def ref(self, prefix):
        self.count[prefix] = self.count.get(prefix, 0) + 1
        return f"{prefix}{self.count[prefix]}"

    def unconnected(self):
        self.nc += 1
        return f"unconnected-{self.nc}"

    def raw(self, ref, value, fp, pins, names=None, sym=None, desc=""):
        """pins: {pad: net or None}. None is a deliberate no-connect."""
        assert ref not in self.parts, ref
        pins = {k: (v if v else None) for k, v in pins.items()}
        p = Part(ref, value, fp, pins, names or {k: k for k in pins}, sym or value, desc)
        p.group = self.group
        self.parts[ref] = p
        return p

    def lib(self, ref, libsym, nets, value=None, fp=None, nc=(), desc=""):
        """A part from KiCad's library. nets: {pin name: net}; nc: pin names left open.
        Every pin must be in one or the other."""
        lib, name = libsym.split(":")
        props, pl = lib_symbol(lib, name)
        pins, names = {}, {}
        for num, nm in pl:
            if nm in nets:
                pins[num] = nets[nm]
            elif nm in nc or nm == "NC":
                pins[num] = None
            else:
                raise KeyError(f"{ref} ({libsym}): pin {num} '{nm}' has no net")
            names[num] = nm
        for k in list(nets) + list(nc):
            assert any(nm == k for _, nm in pl), f"{ref} ({libsym}): no pin named '{k}'"
        return self.raw(ref, value or name, fp or props["Footprint"], pins, names, libsym, desc or props.get("Description", props.get("ki_description", "")))

    # two-pad parts
    def two(self, prefix, value, a, b, fp):
        return self.raw(self.ref(prefix), value, fp, {"1": a, "2": b}, sym=prefix)

    def R(self, value, a, b, size="0402_1005Metric"):
        return self.two("R", value, a, b, f"Resistor_SMD:R_{size}")

    def C(self, value, a, b="GND", size="0402_1005Metric"):
        return self.two("C", value, a, b, f"Capacitor_SMD:C_{size}")

    def nets(self):
        n = {}
        for p in self.parts.values():
            for pad, net in p.pins.items():
                if net:
                    n.setdefault(net, []).append((p.ref, pad))
        return n

    def check(self, single_ok=()):
        """Every net reaches at least two pads, unless it is listed."""
        bad = [k for k, v in self.nets().items() if len(v) < 2 and not k.startswith(single_ok)]
        assert not bad, f"nets with one pad: {bad[:20]}"


# ---------------------------------------------------------------------------------- board

def fp_load(fp):
    lib, name = fp.split(":")
    d = lib if os.path.isdir(lib) else f"{FPDIR}/{lib}.pretty"
    f = pcbnew.FootprintLoad(d, name)
    assert f is not None, fp
    return f


class Board:
    def __init__(self, design, w, h, layers=10):
        self.d, self.w, self.h = design, w, h
        b = self.b = pcbnew.BOARD()
        b.SetCopperLayerCount(layers)
        ds = b.GetDesignSettings()
        ds.SetBoardThickness(MM(1.6))
        ds.m_TrackMinWidth, ds.m_MinClearance = MM(0.09), MM(0.09)
        ds.m_ViasMinSize, ds.m_MinThroughDrill, ds.m_ViasMinAnnularWidth = MM(0.4), MM(0.2), MM(0.1)
        ds.m_CopperEdgeClearance, ds.m_HoleClearance, ds.m_HoleToHoleMin = MM(0.3), MM(0.15), MM(0.2)
        nc = ds.m_NetSettings.m_DefaultNetClass
        nc.SetClearance(MM(0.1)); nc.SetTrackWidth(MM(0.1)); nc.SetViaDiameter(MM(0.45)); nc.SetViaDrill(MM(0.2))
        nc.SetDiffPairWidth(MM(0.1)); nc.SetDiffPairGap(MM(0.1))
        self.net = {}
        self.fp = {}
        self.occ = {"F": [], "B": []}       # placed courtyards: (x1, y1, x2, y2)
        self.vias = {}                      # coarse grid -> [(x, y, radius, net)]
        self.via_at = {}                    # (x, y) -> net
        e = pcbnew.PCB_SHAPE(b); e.SetShape(pcbnew.SHAPE_T_RECT)
        e.SetStart(pcbnew.VECTOR2I(0, 0)); e.SetEnd(pcbnew.VECTOR2I(MM(w), MM(h)))
        e.SetLayer(pcbnew.Edge_Cuts); e.SetWidth(MM(0.1)); b.Add(e)

    def netinfo(self, name):
        if name not in self.net:
            ni = pcbnew.NETINFO_ITEM(self.b, name); self.b.Add(ni); self.net[name] = ni
        return self.net[name]

    @staticmethod
    def bbox(f, margin=0.0):
        """Courtyard box in mm (the pads' box if the footprint draws no courtyard)."""
        xs, ys = [], []
        for g in f.GraphicalItems():
            if g.GetLayer() in (pcbnew.F_CrtYd, pcbnew.B_CrtYd):
                bb = g.GetBoundingBox()
                xs += [bb.GetLeft(), bb.GetRight()]; ys += [bb.GetTop(), bb.GetBottom()]
        if not xs:
            for pad in f.Pads():
                bb = pad.GetBoundingBox()
                xs += [bb.GetLeft(), bb.GetRight()]; ys += [bb.GetTop(), bb.GetBottom()]
        best = (min(xs), min(ys), max(xs), max(ys))
        return tuple(pcbnew.ToMM(v) + s * margin for v, s in zip(best, (-1, -1, 1, 1)))

    def free(self, box, side, both=False):
        for s in ("F", "B") if both else (side,):
            for o in self.occ[s]:
                if box[0] < o[2] and o[0] < box[2] and box[1] < o[3] and o[1] < box[3]:
                    return False
        return box[0] >= 0.5 and box[1] >= 0.5 and box[2] <= self.w - 0.5 and box[3] <= self.h - 0.5

    def place(self, ref, x, y, rot=0, side="F", check=True, edge=False):
        p = self.d.parts[ref]
        f = fp_load(p.fp)
        f.SetReference(ref); f.SetValue(p.value)
        self.b.Add(f)
        f.SetPosition(pcbnew.VECTOR2I(MM(x), MM(y)))
        f.SetOrientationDegrees(rot)
        if side == "B":
            f.Flip(f.GetPosition(), False)
        for pad in f.Pads():
            num = pad.GetNumber()
            if num == "":
                continue
            assert num in p.pins, f"{ref}: footprint pad '{num}' is not in the part ({p.fp})"
            if p.pins[num]:
                pad.SetNet(self.netinfo(p.pins[num]))
        have = {pad.GetNumber() for pad in f.Pads()}
        missing = [k for k in p.pins if k not in have]
        assert not missing, f"{ref}: pins {missing[:8]} have no pad in {p.fp}"
        box = self.bbox(f)
        tht = any(pad.GetAttribute() == pcbnew.PAD_ATTRIB_PTH for pad in f.Pads())
        if check and not edge:
            assert self.free(box, side, tht), f"{ref} at {x},{y} overlaps or is off the board: {box}"
        self.occ[side].append(box)
        if tht:
            self.occ["B" if side == "F" else "F"].append(box)
        p.pos = (x, y, rot, side)
        self.fp[ref] = f
        return f

    def pack(self, refs, region, side="F", gap=0.3, step=0.5, rots=(0, 90)):
        """Put parts in the first free spots of a region (x1, y1, x2, y2), largest first."""
        sizes, tht = {}, {}
        for r in refs:
            f = fp_load(self.d.parts[r].fp); bb = self.bbox(f)
            sizes[r] = ((bb[2] - bb[0]) * (bb[3] - bb[1]), bb)
            tht[r] = any(pad.GetAttribute() == pcbnew.PAD_ATTRIB_PTH for pad in f.Pads())
        for r in sorted(refs, key=lambda r: -sizes[r][0]):
            done = False
            for rot in rots:                       # the first rotation wins wherever it fits at all
                bb = sizes[r][1]
                if rot == 90:                      # KiCad turns anticlockwise with y down: (x, y) -> (y, -x)
                    bb = (bb[1], -bb[2], bb[3], -bb[0])
                if side == "B":
                    bb = (-bb[2], bb[1], -bb[0], bb[3])
                y = region[1] - bb[1] + gap
                while y + bb[3] + gap <= region[3] and not done:
                    x = region[0] - bb[0] + gap
                    while x + bb[2] + gap <= region[2] and not done:
                        box = (x + bb[0] - gap, y + bb[1] - gap, x + bb[2] + gap, y + bb[3] + gap)
                        if self.free(box, side, tht[r]):
                            self.place(r, x, y, rot, side, check=False)
                            done = True
                        x += step
                    y += step
                if done:
                    break
            assert done, f"no room for {r} in {region}"

    # copper ------------------------------------------------------------------------------
    def track(self, net, pts, width=0.1, layer=pcbnew.F_Cu):
        for a, b in zip(pts, pts[1:]):
            t = pcbnew.PCB_TRACK(self.b)
            t.SetStart(pcbnew.VECTOR2I(MM(a[0]), MM(a[1]))); t.SetEnd(pcbnew.VECTOR2I(MM(b[0]), MM(b[1])))
            t.SetWidth(MM(width)); t.SetLayer(layer); t.SetNet(self.netinfo(net)); self.b.Add(t)

    def via_ok(self, x, y, dia, net, clr=0.12):
        k = (int(x // 2), int(y // 2))
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for (vx, vy, vr, vn) in self.vias.get((k[0] + dx, k[1] + dy), ()):
                    need = vr + dia / 2 + (0.1 if vn == net else clr)       # same net: the drills still need a web
                    if math.hypot(vx - x, vy - y) < need:
                        return False
        return 0.6 < x < self.w - 0.6 and 0.6 < y < self.h - 0.6

    def copper_ok(self, x, y, r, net, clr=0.12):
        """True if a round piece of copper of this net fits here among the vias and stubs of other nets."""
        k = (int(x // 2), int(y // 2))
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for (vx, vy, vr, vn) in self.vias.get((k[0] + dx, k[1] + dy), ()):
                    if vn != net and math.hypot(vx - x, vy - y) < vr + r + clr + 0.05:   # 0.05: hole clearance is 0.15
                        return False
        return True

    def note_copper(self, x, y, r, net):
        self.vias.setdefault((int(x // 2), int(y // 2)), []).append((x, y, r, net))

    def via(self, net, x, y, dia=0.45, drill=0.2):
        v = pcbnew.PCB_VIA(self.b)
        v.SetPosition(pcbnew.VECTOR2I(MM(x), MM(y))); v.SetDrill(MM(drill)); v.SetWidth(MM(dia))
        v.SetViaType(pcbnew.VIATYPE_THROUGH); v.SetLayerPair(pcbnew.F_Cu, pcbnew.B_Cu)
        v.SetNet(self.netinfo(net)); self.b.Add(v)
        self.note_copper(x, y, dia / 2, net)
        self.via_at[(round(x, 3), round(y, 3))] = net

    def zone(self, net, layer, pts, priority=0, clearance=0.2, min_w=0.15):
        z = pcbnew.ZONE(self.b)
        z.SetLayer(layer)
        if net:
            z.SetNet(self.netinfo(net))
        o = z.Outline(); o.NewOutline()
        for x, y in pts:
            o.Append(MM(x), MM(y))
        z.SetPadConnection(pcbnew.ZONE_CONNECTION_FULL)
        z.SetLocalClearance(MM(clearance)); z.SetMinThickness(MM(min_w)); z.SetAssignedPriority(priority)
        z.SetIslandRemovalMode(pcbnew.ISLAND_REMOVAL_MODE_ALWAYS)
        self.b.Add(z)
        return z

    def rect(self, x1, y1, x2, y2):
        return [(x1, y1), (x2, y1), (x2, y2), (x1, y2)]

    def fill(self):
        pcbnew.ZONE_FILLER(self.b).Fill(self.b.Zones())

    def save(self, path):
        pcbnew.SaveBoard(path, self.b)

    def pad_xy(self, ref, num):
        for pad in self.fp[ref].Pads():
            if pad.GetNumber() == num:
                p = pad.GetPosition()
                return pcbnew.ToMM(p.x), pcbnew.ToMM(p.y)
        raise KeyError((ref, num))


# ------------------------------------------------------------------------------ footprints

def m2_footprint(path, key):
    """A generic M.2 socket land pattern: 75 positions at 0.5 mm pitch per row, key M or E.

    The pin numbers are the standard's. The pad sizes and the row spacing are NOT from a socket
    maker's drawing: replace this footprint with the chosen socket's before ordering boards."""
    gap = range(59, 67) if key == "M" else range(24, 32)
    name = f"M2_Socket_Key{key}_generic"
    o = [f'(footprint "{name}" (version 20221018) (generator "kit.py") (layer "F.Cu")',
         f'  (descr "M.2 key {key} socket, generic land pattern, verify against the socket datasheet")', '  (attr smd)',
         '  (fp_text reference "REF**" (at 0 6.5) (layer "F.SilkS") (effects (font (size 1 1) (thickness 0.15))))',
         f'  (fp_text value "{name}" (at 0 8) (layer "F.Fab") (effects (font (size 1 1) (thickness 0.15))))']
    for layer, (x1, y1, x2, y2), w in (("F.CrtYd", (-12.5, -1.5, 12.5, 5.5), 0.05), ("F.Fab", (-11, -1, 11, 5), 0.1)):
        for a in ((x1, y1, x2, y1), (x2, y1, x2, y2), (x2, y2, x1, y2), (x1, y2, x1, y1)):
            o.append(f'  (fp_line (start {a[0]} {a[1]}) (end {a[2]} {a[3]}) (stroke (width {w}) (type solid)) (layer "{layer}"))')
    for n in range(1, 76):
        if n in gap:
            continue
        x, y = (38 - n) * 0.25, (0 if n % 2 else 2.5)
        o.append(f'  (pad "{n}" smd rect (at {x:.2f} {y}) (size 0.3 1.6) (layers "F.Cu" "F.Paste" "F.Mask"))')
    for x in (-11.6, 11.6):
        o.append(f'  (pad "MP" smd rect (at {x} 3.2) (size 1.2 2.2) (layers "F.Cu" "F.Paste" "F.Mask"))')
    o.append(")")
    os.makedirs(path, exist_ok=True)
    open(f"{path}/{name}.kicad_mod", "w").write("\n".join(o) + "\n")
    return name


# ------------------------------------------------------------------------------- schematic

def _q(s):
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"') + '"'


def _u():
    return str(uuid.uuid4())


G = 2.54
PER_SIDE = 60           # pins on each side of one unit


def write_schematic(design, path, fp_nick=lambda fp: fp):
    """One flat sheet. Every pin ends in a global label with its net's name (or a no-connect
    mark), so the drawing is the netlist, readable part by part."""
    root = _u()
    libs, insts, cursor = {}, [], [0.0, 0.0, 0.0]       # x of column, y in column, widest in column
    COL_H = 780.0
    EFF = "(effects (font (size 1.27 1.27)))"
    for p in sorted(design.parts.values(), key=lambda p: (p.group, re.sub(r"\d+$", "", p.ref), int(re.sub(r"\D", "", p.ref) or 0))):
        pins = sorted(p.pins, key=lambda k: (re.sub(r"\d+", "", k), int(re.sub(r"\D", "", k) or 0)))
        if len(pins) > 8:               # group by net name so buses read in order
            pins = sorted(pins, key=lambda k: (p.pins[k] is None, str(p.pins[k]), k))
        key = (p.sym, p.fp, tuple((k, p.names[k]) for k in pins))
        if key not in libs:
            nm = re.sub(r"[^A-Za-z0-9_.+-]", "_", f"{p.sym.split(':')[-1]}_{len(libs)}")
            nlen = max(len(p.names[k]) for k in pins)
            w = max(4, math.ceil((nlen * 1.5 + 6) / G)) * G
            units = [pins[i:i + 2 * PER_SIDE] for i in range(0, len(pins), 2 * PER_SIDE)]
            body = [f'    (symbol {_q("brd:" + nm)} (in_bom yes) (on_board yes)',
                    f'      (property "Reference" {_q(re.sub(chr(92) + "d+$", "", p.ref))} (at 0 {G} 0) {EFF})',
                    f'      (property "Value" {_q(p.value)} (at 0 0 0) {EFF})',
                    f'      (property "Footprint" {_q(fp_nick(p.fp))} (at 0 0 0) (effects (font (size 1.27 1.27)) hide))',
                    f'      (property "Datasheet" "" (at 0 0 0) (effects (font (size 1.27 1.27)) hide))']
            geo = []
            for ui, up in enumerate(units, 1):
                left, right = up[:(len(up) + 1) // 2], up[(len(up) + 1) // 2:]
                h = (max(len(left), len(right)) + 1) * G
                body.append(f'      (symbol {_q(f"{nm}_{ui}_1")}')
                body.append(f'        (rectangle (start {-w / 2:.2f} {G:.2f}) (end {w / 2:.2f} {-h + G:.2f}) (stroke (width 0.254) (type default)) (fill (type background)))')
                pos = {}
                for side, col in ((0, left), (1, right)):
                    for i, k in enumerate(col):
                        x = (-w / 2 - 2 * G) if side == 0 else (w / 2 + 2 * G)
                        y = -i * G
                        body.append(f'        (pin passive line (at {x:.2f} {y:.2f} {0 if side == 0 else 180}) (length {2 * G}) '
                                    f'(name {_q(p.names[k] or "~")} {EFF}) (number {_q(k)} {EFF}))')
                        pos[k] = (x, y, side)
                body.append("      )")
                geo.append((pos, h))
            body.append("    )")
            libs[key] = (nm, "\n".join(body), geo, w)
        nm, _, geo, w = libs[key]
        for ui, (pos, h) in enumerate(geo, 1):
            lab = max([len(str(p.pins[k])) for k in pos if p.pins[k]] + [4]) * 1.45 + 6
            bw = math.ceil((w + 4 * G + 2 * lab) / G) * G
            if cursor[1] + h + 3 * G > COL_H:
                cursor = [cursor[0] + cursor[2] + 2 * G, 0.0, 0.0]
            X = round((cursor[0] + bw / 2) / G) * G + 10 * G
            Y = round((cursor[1] + 3 * G) / G) * G + 10 * G
            cursor[1] += h + 3 * G; cursor[2] = max(cursor[2], bw)
            o = [f'  (symbol (lib_id {_q("brd:" + nm)}) (at {X:.2f} {Y:.2f} 0) (unit {ui}) (in_bom yes) (on_board yes) (dnp no) (uuid {_u()})',
                 f'    (property "Reference" {_q(p.ref)} (at {X:.2f} {Y - 2.2 * G:.2f} 0) {EFF})',
                 f'    (property "Value" {_q(p.value)} (at {X:.2f} {Y - 1.4 * G:.2f} 0) {EFF})',
                 f'    (property "Footprint" {_q(fp_nick(p.fp))} (at {X:.2f} {Y:.2f} 0) (effects (font (size 1.27 1.27)) hide))',
                 f'    (property "Datasheet" "" (at {X:.2f} {Y:.2f} 0) (effects (font (size 1.27 1.27)) hide))']
            for k in pos:
                o.append(f'    (pin {_q(k)} (uuid {_u()}))')
            o.append(f'    (instances (project {_q(design.name)} (path {_q("/" + root)} (reference {_q(p.ref)}) (unit {ui}))))')
            o.append("  )")
            for k, (x, y, side) in pos.items():
                ax, ay = X + x, Y - y
                if p.pins[k]:
                    o.append(f'  (global_label {_q(p.pins[k])} (shape passive) (at {ax:.2f} {ay:.2f} {180 if side == 0 else 0}) '
                             f'(effects (font (size 1.27 1.27)) (justify {"right" if side == 0 else "left"})) (uuid {_u()}))')
                else:
                    o.append(f'  (no_connect (at {ax:.2f} {ay:.2f}) (uuid {_u()}))')
            insts.append("\n".join(o))
    W, H = cursor[0] + cursor[2] + 30 * G, COL_H + 30 * G
    out = [f'(kicad_sch (version 20230121) (generator "kit.py")', f'  (uuid {root})', f'  (paper "User" {W:.1f} {H:.1f})',
           "  (lib_symbols"] + [v[1] for v in libs.values()] + ["  )"] + insts + \
          ['  (sheet_instances (path "/" (page "1")))', ")"]
    open(path, "w").write("\n".join(out) + "\n")


def read_netlist(path):
    """{(ref, pad): net} from a KiCad netlist (kicad-cli sch export netlist)."""
    t = sexpr(open(path).read())[0]
    out = {}
    for net in _find(_find(t, "nets")[0], "net"):
        name = _find(net, "name")[0][1]
        for node in _find(net, "node"):
            out[(_find(node, "ref")[0][1], _find(node, "pin")[0][1])] = name
    return out


# ------------------------------------------------------------------- planes and stitching

def _rect_dist(px, py, box):
    dx = max(box[0] - px, 0, px - box[2]); dy = max(box[1] - py, 0, py - box[3])
    return math.hypot(dx, dy)


class Pads:
    """All pads of the board in a coarse grid, to keep new vias off copper of other nets."""
    def __init__(self, board, cell=3.0):
        self.cell, self.g = cell, {}
        for f in board.b.GetFootprints():
            for pad in f.Pads():
                bb = pad.GetBoundingBox()
                box = tuple(pcbnew.ToMM(v) for v in (bb.GetLeft(), bb.GetTop(), bb.GetRight(), bb.GetBottom()))
                tht = pad.GetAttribute() in (pcbnew.PAD_ATTRIB_PTH, pcbnew.PAD_ATTRIB_NPTH)
                side = "T" if tht else ("B" if pad.IsOnLayer(pcbnew.B_Cu) else "F")
                item = (box, pad.GetNetname(), side, pad)
                for i in range(int(box[0] // cell), int(box[2] // cell) + 1):
                    for j in range(int(box[1] // cell), int(box[3] // cell) + 1):
                        self.g.setdefault((i, j), []).append(item)

    def clear(self, x, y, r, net, clr):
        i, j = int(x // self.cell), int(y // self.cell)
        for a in (i - 1, i, i + 1):
            for b in (j - 1, j, j + 1):
                for box, n, side, pad in self.g.get((a, b), ()):
                    if _rect_dist(x, y, box) < r + (0.0 if n == net else clr):
                        if n != net:
                            return False
        return True


def inside(x, y, poly):
    c = False
    for (x1, y1), (x2, y2) in zip(poly, poly[1:] + poly[:1]):
        if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            c = not c
    return c


class Planes:
    """Which net owns which area of which plane layer. shapes: [(net, layer, polygon)], the last
    match wins, so list a layer's base plane first."""
    def __init__(self, shapes):
        self.shapes = shapes
        self.nets = {s[0] for s in shapes}

    def covers(self, net, x, y, margin=0.7):
        owner = {}
        for n, layer, poly in self.shapes:
            if all(inside(x + dx, y + dy, poly) for dx in (-margin, margin) for dy in (-margin, margin)):
                owner[layer] = n
            elif any(inside(x + dx, y + dy, poly) for dx in (-margin, margin) for dy in (-margin, margin)):
                owner[layer] = None                     # on a boundary: nobody's
        return net in owner.values()


def stitch(board, planes, skip=(), dia=0.45, clr=0.13):
    """Give every surface pad of a plane net its own via into the plane, where the plane is.
    Returns (stitched, [(ref, pad, net) left for the router])."""
    pads = Pads(board)
    done, left = 0, []
    for ref, f in board.fp.items():
        if ref in skip:
            continue
        for pad in f.Pads():
            net = pad.GetNetname()
            if net not in planes.nets or pad.GetAttribute() != pcbnew.PAD_ATTRIB_SMD:
                continue
            p = pad.GetPosition(); px, py = pcbnew.ToMM(p.x), pcbnew.ToMM(p.y)
            sz = pad.GetSize(); half = max(pcbnew.ToMM(sz.x), pcbnew.ToMM(sz.y)) / 2
            small = min(pcbnew.ToMM(sz.x), pcbnew.ToMM(sz.y))
            layer = pcbnew.B_Cu if pad.IsOnLayer(pcbnew.B_Cu) else pcbnew.F_Cu
            ok = False
            if board.via_at.get((round(px, 3), round(py, 3))) == net:       # the pad sits on a via already
                done += 1
                continue
            for k in range(0, 14):
                rad = 0.0 if k == 0 else small / 2 + 0.3 + 0.2 * (k - 1)
                for a in range(16 if k else 1):
                    x, y = px + rad * math.cos(a * math.pi / 8), py + rad * math.sin(a * math.pi / 8)
                    if k == 0 and small < dia + 0.1:
                        continue                                       # no via in a pad smaller than the via
                    if not planes.covers(net, x, y):
                        continue
                    if not board.via_ok(x, y, dia, net) or not pads.clear(x, y, dia / 2, net, clr):
                        continue
                    w = min(0.3, max(0.12, small * 0.8))
                    n = max(1, int(rad / 0.1))
                    pts = [(px + (x - px) * i / n, py + (y - py) * i / n) for i in range(n + 1)] if rad else []
                    if any(not pads.clear(qx, qy, w / 2, net, clr) or not board.copper_ok(qx, qy, w / 2, net, clr)
                           for qx, qy in pts):
                        continue                                       # the stub would pass too close to other copper
                    board.via(net, x, y, dia)
                    if rad:
                        board.track(net, [(px, py), (x, y)], w, layer)
                        for qx, qy in pts[1:-1]:
                            board.note_copper(qx, qy, w / 2, net)
                    ok = True
                    break
                if ok:
                    break
            if ok:
                done += 1
            else:
                left.append((ref, pad.GetNumber(), net))
    return done, left
