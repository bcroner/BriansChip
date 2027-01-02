// Grid router for the generated boards. One cell = 0.1 mm; a track runs through cell centres.
//
//   router problem.txt fixed.bin viafixed.bin viakeep.bin routes.txt [rounds]
//
// problem.txt:  W H L nnets, then per net:  id wide ncomp, per component:  npts, then "mask x y" lines
//               (mask: bit per layer; mask with every layer set = a hole through the board, a free layer change)
// fixed.bin:    int32 [L][H][W]: 0 free, -1 closed to everyone, n = only net n may be here
//               (all fixed copper, already grown by clearance + half a track)
// viafixed.bin: the same, grown for the centre of a new via instead of a track
// viakeep.bin:  uint8 [H][W]: 1 = no new hole here (too near an existing hole)
// routes.txt:   S net layer x1 y1 x2 y2 | V net x y | F net comps_left
//
// Spacing between routed tracks: centres of different nets are at least 2 cells apart in x or in y
// (0.2 mm: 0.1 track + 0.1 gap); 3 cells if either is a wide (0.3 mm) net. A diagonal step needs both
// cells beside it to be legal, so a diagonal never cuts a corner.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static int W, H, L, NN;
static int32_t *fixedm, *viafix; // [L][H][W]
static uint32_t *vc_gen; static int16_t *vc_val;   // via_ok cache for the search in hand
static uint8_t *vkeep;           // [H][W]
static int32_t *halo;            // [L][H][W]: 0, net, or -1 where two nets' halos meet
static int32_t *g, *par; static uint32_t *seen, gen = 0;
static int32_t *tmark;           // target component + 1
static uint32_t *thr;            // [H][W] gen stamp: free layer change for the net being routed
static uint32_t *src;            // gen stamp: cell already belongs to the net being routed

typedef struct { int mask, x, y; } Pt;
typedef struct { int n; Pt *p; int done; } Comp;
typedef struct { int32_t *c; int n, cap; } Vec;
typedef struct { int id, wide, nc; Comp *c; Vec cells, vias; int left; long span; } Net;
static Net *nets;

#define IDX(l, x, y) (((size_t)(l) * H + (y)) * W + (x))
static void push(Vec *v, int32_t a) { if (v->n == v->cap) { v->cap = v->cap ? v->cap * 2 : 64; v->c = realloc(v->c, v->cap * sizeof(int32_t)); } v->c[v->n++] = a; }

// ---- heap
typedef struct { int32_t f; int32_t i; } HN;
static HN *heap; static size_t hn, hcap;
static void hpush(int32_t f, int32_t i) {
    if (hn == hcap) { hcap = hcap ? hcap * 2 : 1 << 20; heap = realloc(heap, hcap * sizeof(HN)); }
    size_t k = hn++;
    while (k && heap[(k - 1) / 2].f > f) { heap[k] = heap[(k - 1) / 2]; k = (k - 1) / 2; }
    heap[k].f = f; heap[k].i = i;
}
static HN hpop(void) {
    HN top = heap[0], last = heap[--hn]; size_t k = 0;
    for (;;) { size_t c = 2 * k + 1; if (c >= hn) break; if (c + 1 < hn && heap[c + 1].f < heap[c].f) c++;
        if (heap[c].f >= last.f) break;
        heap[k] = heap[c]; k = c; }
    heap[k] = last; return top;
}

// ---- legality. Returns extra cost (0 = fine), -1 = not allowed. relaxed: other routed nets cost RIP instead.
#define RIP 800
static inline int cell1(int net, int l, int x, int y, int relaxed) {
    if (x < 0 || y < 0 || x >= W || y >= H) return -1;
    size_t i = IDX(l, x, y);
    int32_t f = fixedm[i]; if (f != 0 && f != net) return -1;
    int32_t h = halo[i]; if (h != 0 && h != net) return relaxed ? RIP : -1;
    return 0;
}
static int legal(const Net *n, int l, int x, int y, int relaxed) {
    int c = cell1(n->id, l, x, y, relaxed); if (c < 0) return -1;
    if (n->wide) for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) if (dx || dy) {
        int d = cell1(n->id, l, x + dx, y + dy, relaxed); if (d < 0) return -1; if (d > c) c = d; }
    return c;
}
static int via_ok(const Net *n, int x, int y, int relaxed) {
    size_t q = (size_t)y * W + x;
    if (vc_gen[q] == gen) return vc_val[q];
    int c = 0;
    if (x < 4 || y < 4 || x >= W - 4 || y >= H - 4 || vkeep[q]) c = -1;
    for (int l = 0; l < L && c >= 0; l++) { int32_t f = viafix[IDX(l, x, y)]; if (f != 0 && f != n->id) c = -1; }
    for (int k = 0; k < n->vias.n && c >= 0; k++) { int vx = n->vias.c[k] % W - x, vy = n->vias.c[k] / W - y; if (vx * vx + vy * vy < 49) c = -1; }   // own holes need a web too
    for (int l = 0; l < L && c >= 0; l++) for (int dy = -4; dy <= 4 && c >= 0; dy++) for (int dx = -4; dx <= 4; dx++) {
        if (dx * dx + dy * dy > (n->wide ? 16 : 9)) continue;
        int32_t h = halo[IDX(l, x + dx, y + dy)]; if (h != 0 && h != n->id) { if (!relaxed) { c = -1; break; } c = RIP; }
    }
    vc_gen[q] = gen; vc_val[q] = (int16_t)c;
    return c;
}

// ---- halo: what a committed net closes to the others
static void stamp(int net, int l, int x, int y, int r) {
    for (int dy = -r; dy <= r; dy++) for (int dx = -r; dx <= r; dx++) {
        int X = x + dx, Y = y + dy; if (X < 0 || Y < 0 || X >= W || Y >= H) continue;
        int32_t *h = &halo[IDX(l, X, Y)]; *h = (*h == 0 || *h == net) ? net : -1; }
}
static void stamp_net(const Net *n) {
    int r = n->wide ? 2 : 1;
    for (int k = 0; k < n->cells.n; k++) { int i = n->cells.c[k]; if (i < 0) continue; stamp(n->id, i / (W * H), i % W, (i / W) % H, r); }
    for (int k = 0; k < n->vias.n; k++) { int i = n->vias.c[k], x = i % W, y = i / W;
        for (int l = 0; l < L; l++) for (int dy = -5; dy <= 5; dy++) for (int dx = -5; dx <= 5; dx++)
            if (dx * dx + dy * dy <= (n->wide ? 25 : 18)) { int X = x + dx, Y = y + dy;
                if (X < 0 || Y < 0 || X >= W || Y >= H) continue;
                int32_t *h = &halo[IDX(l, X, Y)]; *h = (*h == 0 || *h == n->id) ? n->id : -1; } }
}
static void rebuild(void) {
    memset(halo, 0, (size_t)L * W * H * sizeof(int32_t));
    for (int k = 0; k < NN; k++) stamp_net(&nets[k]);
}

// ---- one net
static const int DX[8] = {1, -1, 0, 0, 1, 1, -1, -1}, DY[8] = {0, 0, 1, -1, 1, -1, 1, -1};
static void seed(const Net *n, int32_t i, int bx0, int by0, int bx1, int by1) {
    int x = i % W, y = (i / W) % H; (void)n;
    int dx = x < bx0 ? bx0 - x : x > bx1 ? x - bx1 : 0, dy = y < by0 ? by0 - y : y > by1 ? y - by1 : 0;
    int hh = 10 * (dx > dy ? dx : dy) + 4 * (dx < dy ? dx : dy);
    if (seen[i] != gen || g[i] > 0) { seen[i] = gen; g[i] = 0; par[i] = -1; hpush(hh, i); }
}
static void unroute(Net *n) { n->cells.n = 0; n->vias.n = 0; for (int c = 0; c < n->nc; c++) n->c[c].done = 0; n->left = n->nc - 1; }

// Route every component of the net to the first. Returns components left unconnected.
static int route(Net *n, int relaxed, long limit) {
    unroute(n);
    n->c[0].done = 1;
    for (int c = 0; c < n->nc; c++) for (int k = 0; k < n->c[c].n; k++) { Pt *p = &n->c[c].p[k];
        if (p->x < 0 || p->y < 0 || p->x >= W || p->y >= H) { p->mask = 0; continue; } }
    while (n->left > 0) {
        gen++; hn = 0;
        int bx0 = W, by0 = H, bx1 = -1, by1 = -1;
        for (int c = 0; c < n->nc; c++) for (int k = 0; k < n->c[c].n; k++) { Pt *p = &n->c[c].p[k];
            if (p->mask == (1 << L) - 1) thr[(size_t)p->y * W + p->x] = gen;
            for (int l = 0; l < L; l++) if (p->mask >> l & 1) {
                if (!n->c[c].done) { tmark[IDX(l, p->x, p->y)] = c + 1;
                    if (p->x < bx0) bx0 = p->x;
                    if (p->x > bx1) bx1 = p->x;
                    if (p->y < by0) by0 = p->y;
                    if (p->y > by1) by1 = p->y; } } }
        for (int k = 0; k < n->vias.n; k++) thr[n->vias.c[k]] = gen;
        for (int c = 0; c < n->nc; c++) if (n->c[c].done) for (int k = 0; k < n->c[c].n; k++) { Pt *p = &n->c[c].p[k];
            for (int l = 0; l < L; l++) if (p->mask >> l & 1) seed(n, IDX(l, p->x, p->y), bx0, by0, bx1, by1); }
        for (int k = 0; k < n->cells.n; k++) if (n->cells.c[k] >= 0) seed(n, n->cells.c[k], bx0, by0, bx1, by1);
        int32_t found = -1; long steps = 0;
        while (hn) {
            HN t = hpop(); int32_t i = t.i;
            int l = i / (W * H), y = (i / W) % H, x = i % W;
            int dxh = x < bx0 ? bx0 - x : x > bx1 ? x - bx1 : 0, dyh = y < by0 ? by0 - y : y > by1 ? y - by1 : 0;
            int hh = 10 * (dxh > dyh ? dxh : dyh) + 4 * (dxh < dyh ? dxh : dyh);
            if (t.f - hh > g[i]) continue;
            if (tmark[i]) { found = i; break; }
            if (++steps > limit) break;
            for (int d = 0; d < 8; d++) {
                int X = x + DX[d], Y = y + DY[d];
                if (X < 0 || Y < 0 || X >= W || Y >= H) continue;
                int32_t j = IDX(l, X, Y);
                int c = tmark[j] ? cell1(n->id, l, X, Y, relaxed) : legal(n, l, X, Y, relaxed); if (c < 0) continue;
                if (d >= 4) { int a = legal(n, l, X, y, relaxed), b = legal(n, l, x, Y, relaxed); if (a < 0 || b < 0) continue; if (a > c) c = a; if (b > c) c = b; }
                int bend = 0; { int32_t p = par[i]; if (p >= 0 && p / (W * H) == l && (x - p % W != DX[d] || y - (p / W) % H != DY[d])) bend = 6; }
                int ng = g[i] + (d < 4 ? 10 : 14) + c + bend + (l == 0 || l == L - 1 ? 1 : 0);
                if (seen[j] != gen || ng < g[j]) { seen[j] = gen; g[j] = ng; par[j] = i;
                    int ddx = X < bx0 ? bx0 - X : X > bx1 ? X - bx1 : 0, ddy = Y < by0 ? by0 - Y : Y > by1 ? Y - by1 : 0;
                    hpush(ng + 10 * (ddx > ddy ? ddx : ddy) + 4 * (ddx < ddy ? ddx : ddy), j); }
            }
            int free_change = thr[(size_t)y * W + x] == gen, vc = free_change ? 0 : via_ok(n, x, y, relaxed);
            if (vc >= 0) for (int m = 0; m < L; m++) if (m != l) {
                int32_t j = IDX(m, x, y);
                int c = free_change ? 0 : legal(n, m, x, y, relaxed); if (c < 0) continue;
                int ng = g[i] + (free_change ? 2 : 400) + vc + c;
                if (seen[j] != gen || ng < g[j]) { seen[j] = gen; g[j] = ng; par[j] = i; hpush(ng + hh, j); }
            }
        }
        int hit = found >= 0 ? tmark[found] - 1 : -1;
        for (int c = 0; c < n->nc; c++) if (!n->c[c].done) for (int k = 0; k < n->c[c].n; k++) { Pt *p = &n->c[c].p[k];
            for (int l = 0; l < L; l++) if (p->mask >> l & 1) tmark[IDX(l, p->x, p->y)] = 0; }
        if (found < 0) return n->left;
        n->c[hit].done = 1; n->left--;
        for (int32_t i = found; i >= 0; i = par[i]) {
            push(&n->cells, i);
            int32_t p = par[i];
            if (p >= 0 && p / (W * H) != i / (W * H) && thr[(size_t)(i % (W * H))] != gen) {
                int v = i % (W * H), have = 0; for (int k = 0; k < n->vias.n; k++) if (n->vias.c[k] == v) have = 1;
                if (!have) push(&n->vias, v); }
        }
        push(&n->cells, -1);                                             // end of this path
    }
    return 0;
}

// nets whose copper the (relaxed) route of n runs into
static int conflicts(const Net *n, int *out) {
    int cnt = 0; gen++;                            // g = squared distance to the nearest piece of n (0 inside a via's reach)
    for (int k = 0; k < n->cells.n; k++) { int i = n->cells.c[k], l = i / (W * H), x = i % W, y = (i / W) % H; if (i < 0) continue;
        for (int dy = -5; dy <= 5; dy++) for (int dx = -5; dx <= 5; dx++) { int X = x + dx, Y = y + dy;
            if (X < 0 || Y < 0 || X >= W || Y >= H) continue;
            size_t j = IDX(l, X, Y); int d2 = dx * dx + dy * dy;
            if (seen[j] != gen || g[j] > d2) { seen[j] = gen; g[j] = d2; } } }
    for (int k = 0; k < n->vias.n; k++) { int i = n->vias.c[k], x = i % W, y = i / W;
        for (int l = 0; l < L; l++) for (int dy = -8; dy <= 8; dy++) for (int dx = -8; dx <= 8; dx++) { int X = x + dx, Y = y + dy;
            int d2 = dx * dx + dy * dy; if (X < 0 || Y < 0 || X >= W || Y >= H || d2 > 56) continue;
            size_t j = IDX(l, X, Y); int v = d2 <= 25 ? 0 : 18;
            if (seen[j] != gen || g[j] > v) { seen[j] = gen; g[j] = v; } } }
    for (int m = 0; m < NN; m++) { const Net *o = &nets[m]; if (o == n) continue; int hit = 0, w = n->wide || o->wide;
        for (int k = 0; k < o->cells.n && !hit; k++) { int i = o->cells.c[k]; if (i >= 0 && seen[i] == gen && g[i] <= (w ? 8 : 2)) hit = 1; }
        for (int k = 0; k < o->vias.n && !hit; k++) for (int l = 0; l < L && !hit; l++) { size_t j = (size_t)l * W * H + o->vias.c[k];
            if (seen[j] == gen && g[j] <= (w ? 25 : 18)) hit = 1; }
        if (hit) out[cnt++] = m; }
    return cnt;
}

// supply nets first (they need the room), then short before long
static int cmp_span(const void *a, const void *b) { const Net *x = a, *y = b; if (x->wide != y->wide) return y->wide - x->wide;
    long d = x->span - y->span; return d < 0 ? -1 : d > 0; }

int main(int argc, char **argv) {
    if (argc < 6) { fprintf(stderr, "usage\n"); return 2; }
    int rounds = argc > 6 ? atoi(argv[6]) : 30;
    FILE *f = fopen(argv[1], "r"); if (!f || fscanf(f, "%d %d %d %d", &W, &H, &L, &NN) != 4) return 2;
    nets = calloc(NN, sizeof(Net));
    for (int k = 0; k < NN; k++) { Net *n = &nets[k];
        if (fscanf(f, "%d %d %d", &n->id, &n->wide, &n->nc) != 3) return 2;
        n->c = calloc(n->nc, sizeof(Comp)); int x0 = 1 << 30, y0 = 1 << 30, x1 = -1, y1 = -1;
        for (int c = 0; c < n->nc; c++) { Comp *C = &n->c[c]; if (fscanf(f, "%d", &C->n) != 1) return 2; C->p = calloc(C->n, sizeof(Pt));
            for (int i = 0; i < C->n; i++) { Pt *p = &C->p[i]; if (fscanf(f, "%d %d %d", &p->mask, &p->x, &p->y) != 3) return 2;
                if (i == 0) { if (p->x < x0) x0 = p->x; if (p->x > x1) x1 = p->x; if (p->y < y0) y0 = p->y; if (p->y > y1) y1 = p->y; } } }
        n->span = (x1 - x0) + (y1 - y0); n->left = n->nc - 1; }
    fclose(f);
    size_t cells = (size_t)L * W * H;
    fixedm = malloc(cells * 4); f = fopen(argv[2], "rb"); if (!f || fread(fixedm, 4, cells, f) != cells) return 2; fclose(f);
    viafix = malloc(cells * 4); f = fopen(argv[3], "rb"); if (!f || fread(viafix, 4, cells, f) != cells) return 2; fclose(f);
    vc_gen = calloc((size_t)W * H, 4); vc_val = calloc((size_t)W * H, 2);
    vkeep = malloc((size_t)W * H); f = fopen(argv[4], "rb"); if (!f || fread(vkeep, 1, (size_t)W * H, f) != (size_t)W * H) return 2; fclose(f);
    halo = calloc(cells, 4); g = malloc(cells * 4); par = malloc(cells * 4); seen = calloc(cells, 4); tmark = calloc(cells, 4);
    thr = calloc((size_t)W * H, 4); src = NULL;
    qsort(nets, NN, sizeof(Net), cmp_span);

    char *narrowed = calloc(NN, 1);
    int *queue = malloc(sizeof(int) * NN * 4), qn = 0, *conf = malloc(sizeof(int) * NN), failed = 0;
    int V = getenv("ROUTER_V") != NULL;
    long lim = getenv("ROUTER_STEPS") ? atol(getenv("ROUTER_STEPS")) : 3000000L;
    for (int k = 0; k < NN; k++) { if (route(&nets[k], 0, lim)) { if (getenv("ROUTER_V")) fprintf(stderr, "  net %d span %ld: no route\n", nets[k].id, nets[k].span); unroute(&nets[k]); failed++; } else stamp_net(&nets[k]); }
    fprintf(stderr, "first pass: %d of %d nets not routed\n", failed, NN);
    for (int r = 0; r < rounds && failed; r++) {
        qn = 0; for (int k = 0; k < NN; k++) if (nets[k].left) queue[qn++] = k;
        for (int q = 0; q < qn; q++) { Net *n = &nets[queue[q]];
            if (n->left == 0 || n->span < 0) continue;                       // put back in meanwhile, or known hopeless
            if (route(n, 0, lim) == 0) { stamp_net(n); continue; }
            if (route(n, 1, 3 * lim)) { unroute(n);
                if (n->wide) { n->wide = 0; narrowed[n - nets] = 1; if (V) fprintf(stderr, "  net %d: no room at 0.3 mm, will try 0.1 mm\n", n->id); }
                else { n->span = -1; if (V) fprintf(stderr, "  net %d: closed in by fixed copper\n", n->id); }
                continue; }
            int nc = conflicts(n, conf);
            for (int c = 0; c < nc; c++) unroute(&nets[conf[c]]);
            rebuild();                                                       // n is in, the nets in its way are out
            int back = 0;
            for (int c = 0; c < nc; c++) { Net *o = &nets[conf[c]]; if (route(o, 0, lim) == 0) { stamp_net(o); back++; } else unroute(o); }
            if (V) fprintf(stderr, "  net %d in, %d nets moved aside, %d of them back\n", n->id, nc, back);
        }
        failed = 0; for (int k = 0; k < NN; k++) if (nets[k].left) failed++;
        fprintf(stderr, "round %d: %d nets not routed\n", r + 1, failed);
    }

    f = fopen(argv[5], "w");
    for (int k = 0; k < NN; k++) { Net *n = &nets[k];
        if (n->left) { fprintf(f, "F %d %d\n", n->id, n->left); continue; }
        if (narrowed[k]) fprintf(f, "N %d\n", n->id);
        for (int v = 0; v < n->vias.n; v++) fprintf(f, "V %d %d %d\n", n->id, n->vias.c[v] % W, n->vias.c[v] / W);
        // cells are stored path by path (-1 between paths); runs of steps in one direction become one segment
        int sx = 0, sy = 0, px = 0, py = 0, pl = -1, ddx = 0, ddy = 0, open = 0;
        for (int c = 0; c < n->cells.n; c++) {
            int i = n->cells.c[c];
            int l = i < 0 ? -1 : i / (W * H), x = i < 0 ? 0 : i % W, y = i < 0 ? 0 : (i / W) % H;
            int step = open && l == pl && (x != px || y != py);
            if (step && (sx != px || sy != py) && (x - px != ddx || y - py != ddy)) {          // a bend
                fprintf(f, "S %d %d %d %d %d %d\n", n->id, pl, sx, sy, px, py); sx = px; sy = py; }
            if (step) { ddx = x - px; ddy = y - py; px = x; py = y; continue; }
            if (open && (sx != px || sy != py)) fprintf(f, "S %d %d %d %d %d %d\n", n->id, pl, sx, sy, px, py);
            open = i >= 0; pl = l; sx = px = x; sy = py = y; ddx = ddy = 0;
        }
    }
    fclose(f);
    return failed ? 1 : 0;
}
