// The mapped netlist of the decoder under reset, every register, memory bit and input UNKNOWN at the start (tools/gate_powerup_net.py; K60-289).
// Three values, from K60-293's run: an unknown spreads through every cell whose output depends on it, each cell by itself, so more may come out unknown than is, never
// less. A register that is known after n clocks of reset has that value from EVERY start: a one-hot state with no bit set or with several is among them.
// Arguments: netlist (tools/chip_power.py replay_netlist), clocks, then "net=value" for nets held at a value from the start (an input, a register's output, the gate's
// enable), "?net" for nets to print in every clock. Output: "NET <net> <a digit a clock>", then "REG <first clock from which on it is known, -1 never> <value>", one line a register.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <map>
#include <string>
#include <vector>
using namespace std; typedef vector<int> V;
struct Cell { uint64_t tt; int out, k, in[6]; const uint8_t* t; };
struct FF { int d, q, en; };
struct Port { bool wr; V en, a, d; };
struct Mem { int w, depth; vector<uint8_t> m; vector<Port> p; };
static uint8_t merge(uint8_t a, uint8_t b) { return a == b ? a : 2; }
static V vec(istream& f) { int n; f >> n; V v(n); for (int& x : v) f >> x; return v; }
int main(int argc, char** argv) {
    ifstream f(argv[1]); long R = atol(argv[2]); map<int, int> hold; V show;
    for (int i = 3; i < argc; i++) { string s = argv[i]; if (s[0] == '?') show.push_back(atoi(s.c_str() + 1)); else hold[atoi(s.c_str())] = atoi(s.c_str() + s.find('=') + 1); }
    vector<Cell> c; vector<FF> ff; vector<Mem> mem; V in, out; int nn = 0; string t;
    while (f >> t) {
        if (t == "N") f >> nn;
        else if (t == "I") in = vec(f);
        else if (t == "O") out = vec(f);
        else if (t == "C") { Cell x{}; f >> x.out >> hex >> x.tt >> dec; V v = vec(f); x.k = v.size(); for (int i = 0; i < x.k; i++) x.in[i] = v[i]; c.push_back(x); }
        else if (t == "F") { FF x; uint32_t id; f >> x.d >> x.q >> x.en >> id; ff.push_back(x); }
        else if (t == "M") { Mem m; f >> m.w >> m.depth; m.m.assign((size_t)m.w * m.depth, 2); mem.push_back(m); }
        else if (t == "R" || t == "W") { Port p; p.wr = t == "W"; p.en = vec(f); p.a = vec(f); p.d = vec(f); mem.back().p.push_back(p); }
        else { fprintf(stderr, "netlist_reset: %s?\n", t.c_str()); return 2; }
    }
    int NC = c.size(); V drv(nn, -1); vector<uint8_t> known(nn, 0); known[0] = known[1] = 1;      // (a net that nothing drives stays unknown)
    for (int i = 0; i < NC; i++) { if (drv[c[i].out] >= 0) { fprintf(stderr, "net %d driven twice\n", c[i].out); return 2; } drv[c[i].out] = i; }
    { vector<V> rd(nn); V need(NC, 0), order; for (int i = 0; i < NC; i++) for (int k = 0; k < c[i].k; k++) { rd[c[i].in[k]].push_back(i); need[i] += drv[c[i].in[k]] >= 0; }
      for (int i = 0; i < NC; i++) if (!need[i]) order.push_back(i);
      for (size_t j = 0; j < order.size(); j++) for (int r : rd[c[order[j]].out]) if (!--need[r]) order.push_back(r);
      if ((int)order.size() != NC) { fprintf(stderr, "a combinational loop\n"); return 2; }
      vector<Cell> n; for (int i : order) n.push_back(c[i]); c.swap(n); }
    map<pair<uint64_t, int>, vector<uint8_t>> tab;
    for (Cell& x : c) {
        auto& y = tab[{x.tt, x.k}];
        if (y.empty()) { y.assign(1u << (2 * x.k), 2); for (int i = 0; i < 1 << (2 * x.k); i++) { int seen = 0;
            for (int j = 0; j < 1 << x.k; j++) { bool fits = true; for (int b = 0; b < x.k; b++) { int u = i >> (2 * b) & 3; fits &= u >= 2 || u == (j >> b & 1); } if (fits) seen |= 1 << (x.tt >> j & 1); }
            y[i] = seen == 1 ? 0 : seen == 2 ? 1 : 2; } }
        x.t = y.data(); }
    vector<uint8_t> v(nn, 2); v[0] = 0; v[1] = 1;
    auto put = [&](int n, int x) { auto h = hold.find(n); v[n] = h == hold.end() ? x : h->second; };
    for (auto& h : hold) v[h.first] = h.second;
    vector<string> seen(show.size()); vector<long> since(ff.size(), -1); vector<uint8_t> nd(ff.size()); vector<pair<int, int>> rq;
    for (long k = 0; k <= R; k++) {
        for (Cell& x : c) { int s = 0; for (int i = 0; i < x.k; i++) s |= v[x.in[i]] << (2 * i); put(x.out, x.t[s]); }
        for (size_t i = 0; i < ff.size(); i++) if (v[ff[i].q] == 2) since[i] = -1; else if (since[i] < 0) since[i] = k;
        if (k == R) break;
        for (size_t i = 0; i < show.size(); i++) seen[i] += "01x"[v[show[i]]];
        for (size_t i = 0; i < ff.size(); i++) { int en = v[ff[i].en]; nd[i] = en == 1 ? v[ff[i].d] : en ? merge(v[ff[i].d], v[ff[i].q]) : v[ff[i].q]; }
        rq.clear();
        for (Mem& m : mem) for (int wr = 0; wr < 2; wr++) for (Port& p : m.p) if (p.wr == (wr == 1)) {       // reads first: a macro reads what was there
            bool on = false, sure = false, ax = false; for (int x : p.en) { on |= v[x] != 0; sure |= v[x] == 1; } if (!on) continue;
            size_t ad = 0; int dw = p.d.size(), nw = dw / m.w; for (size_t i = 0; i < p.a.size(); i++) { ad |= (size_t)(v[p.a[i]] == 1) << i; ax |= v[p.a[i]] == 2; } ad &= ~(size_t)(nw - 1);
            if (ax) { for (int i = 0; i < dw; i++) if (!wr) rq.push_back({p.d[i], 2}); else if (v[p.en[i]]) for (size_t j = i % m.w; j < m.m.size(); j += m.w) m.m[j] = merge(m.m[j], v[p.d[i]]); continue; }
            if (ad + nw > (size_t)m.depth) { if (!wr) for (int x : p.d) rq.push_back({x, 2}); continue; }
            uint8_t* w = &m.m[ad * m.w];
            for (int i = 0; i < dw; i++) if (!wr) rq.push_back({p.d[i], sure ? w[i] : merge(w[i], v[p.d[i]])}); else if (int en = v[p.en[i]]) w[i] = en == 1 ? v[p.d[i]] : merge(w[i], v[p.d[i]]);
        }
        for (size_t i = 0; i < ff.size(); i++) put(ff[i].q, nd[i]);
        for (auto& x : rq) put(x.first, x.second);
    }
    for (size_t i = 0; i < show.size(); i++) printf("NET %d %s\n", show[i], seen[i].c_str());
    for (size_t i = 0; i < ff.size(); i++) printf("REG %ld %c\n", since[i], "01x"[v[ff[i].q]]);
}
