// The outputs of a gate netlist over a recording, clock by clock (tools/chip_power.py function, docs/chip-power.md; K60-283).
// Two values, no delays, and only cells whose inputs changed are evaluated: nothing to compile per netlist, and idle clocks cost little.
// A clock gate clocks its flip-flops when its enable is 1 at the rising edge, which is what its latch does with an enable that has settled
// while the clock is low (OpenSTA checks that it has).
// Arguments: netlist file, seed (0: registers and memories start at 0), clocks. stdin: "<inputs hex> <outputs hex> <n>" as chip_power_rec.py writes.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>
using namespace std; typedef vector<int> V;
struct Cell { int out, k, in[6]; uint64_t tt; int lev; bool q; };
struct FF { int d, q, en; uint32_t id; };
struct Port { bool wr; V en, a, d; };
struct Mem { int w, depth; vector<uint8_t> m; vector<Port> p; };
static uint32_t seed;
static uint32_t draw(uint32_t id) {
    if (!seed) return 0;
    uint32_t x = id ^ (seed * 0x9E3779B1u); x ^= x >> 15; x *= 0x85EBCA6Bu; x ^= x >> 13; x *= 0xC2B2AE35u; x ^= x >> 16; return x;
}
static V vec(istream& f) { int n; f >> n; V v(n); for (int& x : v) f >> x; return v; }
static int hexbit(const string& s, int b) { int i = (int)s.size() - 1 - b / 4; if (i < 0) return 0; int c = s[i]; c = c <= '9' ? c - '0' : (c | 32) - 'a' + 10; return c >> (b % 4) & 1; }
int main(int argc, char** argv) {
    ifstream f(argv[1]); seed = atoi(argv[2]); long limit = atol(argv[3]);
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
    // levels, and who reads a net
    V drv(nn, -1); vector<V> rd(nn); int NC = c.size(), maxl = 0;
    for (int i = 0; i < NC; i++) { if (drv[c[i].out] >= 0) { fprintf(stderr, "net %d driven twice\n", c[i].out); return 2; } drv[c[i].out] = i; }
    V need(NC, 0), order; for (int i = 0; i < NC; i++) for (int k = 0; k < c[i].k; k++) { rd[c[i].in[k]].push_back(i); need[i] += drv[c[i].in[k]] >= 0; }
    for (int i = 0; i < NC; i++) if (!need[i]) order.push_back(i);
    for (size_t j = 0; j < order.size(); j++) { Cell& x = c[order[j]]; maxl = max(maxl, x.lev); for (int r : rd[x.out]) { c[r].lev = max(c[r].lev, x.lev + 1); if (!--need[r]) order.push_back(r); } }
    if ((int)order.size() != NC) { fprintf(stderr, "a combinational loop\n"); return 2; }
    vector<uint8_t> v(nn, 0); v[1] = 1; vector<V> todo(maxl + 1);
    auto put = [&](int n, int x) { if (v[n] != x) { v[n] = x; for (int r : rd[n]) if (!c[r].q) { c[r].q = true; todo[c[r].lev].push_back(r); } } };
    long ones = 0; for (FF& x : ff) { v[x.q] = draw(x.id) & 1; ones += v[x.q]; }
    for (int i = 0; i < NC; i++) { c[i].q = true; todo[c[i].lev].push_back(i); }
    const int NI = in.size(), NO = out.size(), WO = (NO + 31) / 32; vector<uint32_t> q(WO), e(WO), dm(WO); vector<uint8_t> nd(ff.size()); vector<pair<int, int>> rq;
    uint64_t dg = 1469598103934665603ull; long k = 0, errs = 0, last = -1, n; string a, b, pa;
    while (k < limit && (cin >> a >> b >> n)) {
        for (int i = 0; i < NI; i++) put(in[i], hexbit(a, i));
        for (int i = 0; i < WO; i++) e[i] = 0;
        for (int i = 0; i < NO; i++) e[i / 32] |= (uint32_t)hexbit(b, i) << (i % 32);
        for (long r = 0; r < n && k < limit; r++, k++) {
            for (V& l : todo) { for (size_t j = 0; j < l.size(); j++) { Cell& x = c[l[j]]; x.q = false; int s = 0; for (int i = 0; i < x.k; i++) s |= v[x.in[i]] << i; put(x.out, x.tt >> s & 1); } l.clear(); }
            for (int i = 0; i < WO; i++) q[i] = 0;
            for (int i = 0; i < NO; i++) q[i / 32] |= (uint32_t)v[out[i]] << (i % 32);
            bool bad = false; for (int i = 0; i < WO; i++) { dg = (dg ^ q[i]) * 1099511628211ull; if (k > 2 && q[i] != e[i]) { bad = true; dm[i] |= q[i] ^ e[i]; } }
            if (bad) { errs++; last = k; }
            // the edge: everything is sampled first
            for (size_t i = 0; i < ff.size(); i++) nd[i] = v[ff[i].en] ? v[ff[i].d] : v[ff[i].q];
            rq.clear();
            for (Mem& m : mem) for (int wr = 0; wr < 2; wr++) for (Port& p : m.p) if (p.wr == (wr == 1)) {
                bool on = false; for (int x : p.en) on |= v[x]; if (!on) continue;
                int ad = 0, dw = p.d.size(), nw = dw / m.w; for (size_t i = 0; i < p.a.size(); i++) ad |= v[p.a[i]] << i; ad &= ~(nw - 1);
                if (ad + nw > m.depth) { if (!wr) for (int x : p.d) rq.push_back({x, 0}); continue; }
                uint8_t* w = &m.m[(size_t)ad * m.w];
                for (int i = 0; i < dw; i++) if (!wr) rq.push_back({p.d[i], w[i]}); else if (v[p.en[i]]) w[i] = v[p.d[i]];
            }
            for (size_t i = 0; i < ff.size(); i++) put(ff[i].q, nd[i]);
            for (auto& x : rq) put(x.first, x.second);
        }
    }
    printf("REPLAY: %ld clocks, %ld mismatches -> %s\nONES %ld\nDIGEST %016lx\n", k, errs, errs || k < 4 ? "FAIL" : "PASS", ones, (unsigned long)dg);
    if (errs) { printf("DIFFER until clock %ld bits ", last); for (int i = WO - 1; i >= 0; i--) printf("%08x", dm[i]); printf("\n"); }
    return errs != 0;
}
