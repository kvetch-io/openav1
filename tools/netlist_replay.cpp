// The outputs of a gate netlist over a recording, clock by clock (tools/chip_power.py function, docs/chip-power.md; K60-283).
// Two values, no delays, and only cells whose inputs changed are evaluated: nothing to compile per netlist, and idle clocks cost little.
// A clock gate clocks its flip-flops when its enable is 1 at the rising edge, which is what its latch does with an enable that has settled
// while the clock is low (OpenSTA checks that it has).
// Seed x (K60-297): registers and memories start UNKNOWN, a third value that spreads through every cell whose output depends on it (each cell by itself: more may
// come out unknown than is, never less). An output that is known then is the same from every power-up state. A line "<any> <any> 0" switches the block off and on again.
// Arguments: netlist file, seed (0: registers and memories start at 0; x), clocks, then "lo:width:in:delay" for outputs lo .. lo+width-1 that
// count only where input bit `in` is 1 in this clock (delay 0) or was in the one before (1): VALID counts the mismatches that are left. stdin: "<inputs hex> <outputs hex> <n>" as chip_power_rec.py writes.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <vector>
using namespace std; typedef vector<int> V;
struct Cell { uint64_t tt; int out, k, in[6]; const uint8_t* t; };
struct FF { int d, q, en; uint32_t id; };
struct Port { bool wr; V en, a, d; };
struct Mem { int w, depth; vector<uint8_t> m; vector<Port> p; };
static uint32_t seed; static bool unk;
struct Group { int lo, w, in, d; };
static uint8_t merge(uint8_t a, uint8_t b) { return a == b ? a : 2; }
static uint32_t draw(uint32_t id) {
    if (!seed) return 0;
    uint32_t x = id ^ (seed * 0x9E3779B1u); x ^= x >> 15; x *= 0x85EBCA6Bu; x ^= x >> 13; x *= 0xC2B2AE35u; x ^= x >> 16; return x;
}
static V vec(istream& f) { int n; f >> n; V v(n); for (int& x : v) f >> x; return v; }
static int hexbit(const string& s, int b) { int i = (int)s.size() - 1 - b / 4; if (i < 0) return 0; int c = s[i]; c = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; return c >> (b % 4) & 1; }
int main(int argc, char** argv) {
    ifstream f(argv[1]); unk = argv[2][0] == 'x'; seed = unk ? 0 : atoi(argv[2]); vector<Group> gr; for (int i = 4; i < argc; i++) { Group g; if (sscanf(argv[i], "%d:%d:%d:%d", &g.lo, &g.w, &g.in, &g.d) != 4) return 2; gr.push_back(g); } long limit = atol(argv[3]);
    vector<Cell> c; vector<FF> ff; vector<Mem> mem; V in, out; int nn = 0; string t;
    while (f >> t) {
        if (t == "N") f >> nn;
        else if (t == "I") in = vec(f);
        else if (t == "O") out = vec(f);
        else if (t == "C") { Cell x{}; V v; f >> x.out >> hex >> x.tt >> dec; v = vec(f); x.k = v.size(); for (int i = 0; i < x.k; i++) x.in[i] = v[i]; c.push_back(x); }
        else if (t == "F") { FF x; f >> x.d >> x.q >> x.en >> x.id; ff.push_back(x); }
        else if (t == "M") { Mem m; f >> m.w >> m.depth; m.m.resize((size_t)m.w * m.depth); for (int i = 0; i < m.depth; i++) for (int b = 0; b < m.w; b++) m.m[(size_t)i * m.w + b] = draw(i + m.w - 1) >> (b % 32) & 1; mem.push_back(m); }
        else if (t == "R" || t == "W") { Port p; p.wr = t == "W"; p.en = vec(f); p.a = vec(f); p.d = vec(f); mem.back().p.push_back(p); }
        else { fprintf(stderr, "netlist_replay: %s?\n", t.c_str()); return 2; }
    }
    // the cells in topological order: one ascending scan over the marked ones settles the logic, since a cell only marks later ones
    V drv(nn, -1); int NC = c.size();
    for (int i = 0; i < NC; i++) { if (drv[c[i].out] >= 0) { fprintf(stderr, "net %d driven twice\n", c[i].out); return 2; } drv[c[i].out] = i; }
    { vector<V> rd(nn); V need(NC, 0), order; for (int i = 0; i < NC; i++) for (int k = 0; k < c[i].k; k++) { rd[c[i].in[k]].push_back(i); need[i] += drv[c[i].in[k]] >= 0; }
      for (int i = 0; i < NC; i++) if (!need[i]) order.push_back(i);
      for (size_t j = 0; j < order.size(); j++) for (int r : rd[c[order[j]].out]) if (!--need[r]) order.push_back(r);
      if ((int)order.size() != NC) { fprintf(stderr, "a combinational loop\n"); return 2; }
      vector<Cell> n; for (int i : order) n.push_back(c[i]); c.swap(n); }
    // the nets numbered as they are used: constants, registers, then the cells' outputs in the cells' order
    { V nw(nn, -1); int n = 2; nw[0] = 0; nw[1] = 1; auto use = [&](int x) { if (nw[x] < 0) nw[x] = n++; };
      for (FF& x : ff) use(x.q); for (Cell& x : c) use(x.out); for (int i = 0; i < nn; i++) use(i);
      auto m = [&](V& v) { for (int& x : v) x = nw[x]; }; m(in); m(out);
      for (FF& x : ff) { x.d = nw[x.d]; x.q = nw[x.q]; x.en = nw[x.en]; } for (Cell& x : c) { x.out = nw[x.out]; for (int k = 0; k < x.k; k++) x.in[k] = nw[x.in[k]]; }
      for (Mem& x : mem) for (Port& p : x.p) { m(p.en); m(p.a); m(p.d); } }
    V at(nn + 1, 0), rd; for (Cell& x : c) for (int k = 0; k < x.k; k++) at[x.in[k] + 1]++;
    for (int i = 0; i < nn; i++) at[i + 1] += at[i]; rd.resize(at[nn]); { V w(at); for (int i = 0; i < NC; i++) for (int k = 0; k < c[i].k; k++) rd[w[c[i].in[k]]++] = i; }
    map<pair<uint64_t, int>, vector<uint8_t>> tab;               // a cell's output for inputs of two bits each: 0, 1, 2 unknown
    for (Cell& x : c) {
        auto& y = tab[{x.tt, x.k}]; if (y.empty()) { y.assign(1u << (2 * x.k), 2); for (int i = 0; i < 1 << (2 * x.k); i++) { int seen = 0;
            for (int j = 0; j < 1 << x.k; j++) { bool fits = true; for (int b = 0; b < x.k; b++) { int u = i >> (2 * b) & 3; fits &= u == 2 || u == (j >> b & 1); } if (fits) seen |= 1 << (x.tt >> j & 1); }
            y[i] = seen == 1 ? 0 : seen == 2 ? 1 : 2; } }
        x.t = y.data(); }
    vector<uint8_t> v(nn, 0); v[1] = 1; const int NW = (NC + 63) / 64; vector<uint64_t> todo(NW, 0);
    auto put = [&](int n, int x) { if (v[n] != x) { v[n] = x; for (int i = at[n]; i < at[n + 1]; i++) todo[rd[i] >> 6] |= 1ull << (rd[i] & 63); } };
    long ones = 0; vector<vector<uint8_t>> m0; for (Mem& x : mem) { if (unk) fill(x.m.begin(), x.m.end(), 2); m0.push_back(x.m); }
    for (Mem& x : mem) if (unk) for (Port& p : x.p) if (!p.wr) for (int n : p.d) v[n] = 2;
    for (FF& x : ff) { v[x.q] = unk ? 2 : draw(x.id) & 1; ones += v[x.q] == 1; }
    for (int i = 0; i < NC; i++) todo[i >> 6] |= 1ull << (i & 63);
    const int NI = in.size(), NO = out.size(), WO = (NO + 31) / 32; vector<uint32_t> q(WO), e(WO), dm(WO), un(WO), vm(WO), dv(WO); vector<uint8_t> was(gr.size(), 0); long errv = 0, lastv = -1, kp = 0; vector<uint8_t> nd(ff.size()); vector<pair<int, int>> rq;
    uint64_t dg = 1469598103934665603ull; long k = 0, errs = 0, last = -1, n; string a, b, pa;
    while (k < limit && (cin >> a >> b >> n)) {
        if (!n) {                                                // off and on again
            for (FF& x : ff) put(x.q, unk ? 2 : draw(x.id) & 1); for (size_t i = 0; i < mem.size(); i++) mem[i].m = m0[i];
            for (Mem& x : mem) for (Port& p : x.p) if (!p.wr) for (int y : p.d) put(y, unk ? 2 : 0);
            kp = 0; fill(was.begin(), was.end(), 0); continue;
        }
        for (int i = 0; i < NI; i++) put(in[i], hexbit(a, i));
        for (int i = 0; i < WO; i++) e[i] = 0;
        for (int i = 0; i < NO; i++) e[i / 32] |= (uint32_t)hexbit(b, i) << (i % 32);
        for (long r = 0; r < n && k < limit; r++, k++, kp++) {
            for (int w = 0; w < NW; w++) while (todo[w]) {
                Cell& x = c[w * 64 + __builtin_ctzll(todo[w])]; todo[w] &= todo[w] - 1; int s = 0; for (int i = 0; i < x.k; i++) s |= v[x.in[i]] << (2 * i); put(x.out, x.t[s]);
            }
            for (int i = 0; i < WO; i++) q[i] = un[i] = 0;
            for (int i = 0; i < NO; i++) { q[i / 32] |= (uint32_t)(v[out[i]] == 1) << (i % 32); un[i / 32] |= (uint32_t)(v[out[i]] == 2) << (i % 32); }
            for (int i = 0; i < WO; i++) vm[i] = ~0u;
            for (size_t g = 0; g < gr.size(); g++) { bool now = hexbit(a, gr[g].in), on = gr[g].d ? was[g] : now; was[g] = now; if (!on) for (int i = gr[g].lo; i < gr[g].lo + gr[g].w; i++) vm[i / 32] &= ~(1u << (i % 32)); }
            bool bad = false, badv = false; for (int i = 0; i < WO; i++) { dg = (dg ^ q[i]) * 1099511628211ull; uint32_t x = (q[i] ^ e[i]) | un[i]; if (kp > 2 && x) { bad = true; dm[i] |= x; if (x & vm[i]) { badv = true; dv[i] |= x & vm[i]; } } }
            if (bad) { errs++; last = k; } if (badv) { errv++; lastv = k; }
            // the edge: everything is sampled first
            for (size_t i = 0; i < ff.size(); i++) { int en = v[ff[i].en]; nd[i] = en == 1 ? v[ff[i].d] : en ? merge(v[ff[i].d], v[ff[i].q]) : v[ff[i].q]; }
            rq.clear();
            for (Mem& m : mem) for (int wr = 0; wr < 2; wr++) for (Port& p : m.p) if (p.wr == (wr == 1)) {
                bool on = false, sure = false, ax = false; for (int x : p.en) { on |= v[x] != 0; sure |= v[x] == 1; } if (!on) continue;
                int ad = 0, dw = p.d.size(), nw = dw / m.w; for (size_t i = 0; i < p.a.size(); i++) { ad |= (v[p.a[i]] == 1) << i; ax |= v[p.a[i]] == 2; } ad &= ~(nw - 1);
                if (ax) {                                        // to or from any word
                    for (int i = 0; i < dw; i++) if (!wr) rq.push_back({p.d[i], 2}); else if (v[p.en[i]]) for (size_t j = i % m.w; j < m.m.size(); j += m.w) m.m[j] = merge(m.m[j], v[p.d[i]]);
                    continue;
                }
                if (ad + nw > m.depth) { if (!wr) for (int x : p.d) rq.push_back({x, 0}); continue; }
                uint8_t* w = &m.m[(size_t)ad * m.w];
                for (int i = 0; i < dw; i++) if (!wr) rq.push_back({p.d[i], sure ? w[i] : merge(w[i], v[p.d[i]])}); else if (int en = v[p.en[i]]) w[i] = en == 1 ? v[p.d[i]] : merge(w[i], v[p.d[i]]);
            }
            for (size_t i = 0; i < ff.size(); i++) put(ff[i].q, nd[i]);
            for (auto& x : rq) put(x.first, x.second);
        }
    }
    printf("REPLAY: %ld clocks, %ld mismatches -> %s\nONES %ld\nDIGEST %016lx\n", k, errs, errs || k < 4 ? "FAIL" : "PASS", ones, (unsigned long)dg);
    if (errs) { printf("DIFFER until clock %ld bits ", last); for (int i = WO - 1; i >= 0; i--) printf("%08x", dm[i]); printf("\n"); }
    if (!gr.empty()) { printf("VALID %ld", errv); if (errv) { printf(" last %ld bits ", lastv); for (int i = WO - 1; i >= 0; i--) printf("%08x", dv[i]); } printf("\n"); }
    return errs != 0;
}
