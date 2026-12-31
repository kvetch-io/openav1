// Test patterns for stuck-at faults of a netlist with scan chains: the engine behind tools/scan_atpg.py (docs/chip-test.md, K60-305).
// Random patterns first, 64 at a time, each fault simulated alone and dropped when found; then a SAT solver for every fault left, which gives a
// pattern or proves that none exists; then patterns nobody needs are taken out. Values are 0, 1 and unknown (two bits, h: is 1, l: is 0): a flip-flop
// outside the chain is unknown when the pattern begins. K captures a pattern; what the outputs and the chain hold after the last one is compared.
//   scan_atpg <model> <out prefix> [-k captures] [-seed n] [-conflicts n] [-dump n]
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <omp.h>
#include <random>
#include <string>
#include <vector>
using namespace std; typedef uint64_t W;
struct Cube { uint8_t care, val; };
struct Table { int k; vector<Cube> on, off; };               // prime implicants of the function and of its complement
static vector<Cube> primes(int k, uint64_t tt) {
    vector<Cube> all, r;
    for (int care = 0; care < (1 << k); care++) for (int val = care;; val = (val - 1) & care) {
        bool ok = true; for (int m = 0; m < (1 << k) && ok; m++) if ((m & care) == val && !((tt >> m) & 1)) ok = false;
        if (ok) all.push_back({(uint8_t)care, (uint8_t)val});
        if (!val) break;
    }
    for (auto &a : all) { bool p = true; for (auto &b : all) if (b.care != a.care && (b.care & a.care) == b.care && (a.val & b.care) == b.val) p = false; if (p) r.push_back(a); }
    return r;
}
enum { IN, STATE, GATE };
struct Node { int type, scan = 0, next = -1, table = -1, level = 0; vector<int> in, out, states; bool obs = false; };
struct Fault { int node, pin, sa; string name; int st = 0; };    // st: 0 open, 1 found, 2 proven untestable, 3 given up
static vector<Node> N; static vector<Table> T; static vector<Fault> F; static vector<int> free_, order_; static int K = 1, levels = 0;
static inline void eval(const Table &t, const W *h, const W *l, W &oh, W &ol) {
    oh = ol = 0;
    for (auto &c : t.on) { W a = ~0ull; for (int i = 0; i < t.k; i++) if (c.care >> i & 1) a &= (c.val >> i & 1) ? h[i] : l[i]; oh |= a; }
    for (auto &c : t.off) { W a = ~0ull; for (int i = 0; i < t.k; i++) if (c.care >> i & 1) a &= (c.val >> i & 1) ? h[i] : l[i]; ol |= a; }
}
struct Good { vector<vector<W>> h, l; };
static void simulate(const vector<W> &pat, Good &g) {            // pat: a word for each entry of free_
    g.h.assign(K, vector<W>(N.size(), 0)); g.l = g.h;
    for (int f = 0; f < K; f++) {
        for (size_t i = 0; i < free_.size(); i++) if (f == 0 || N[free_[i]].type == IN) { g.h[f][free_[i]] = pat[i]; g.l[f][free_[i]] = ~pat[i]; }
        if (f) for (size_t n = 0; n < N.size(); n++) if (N[n].type == STATE) { g.h[f][n] = g.h[f-1][N[n].next]; g.l[f][n] = g.l[f-1][N[n].next]; }
        for (int n : order_) { W h[6], l[6]; auto &x = N[n]; for (size_t i = 0; i < x.in.size(); i++) { h[i] = g.h[f][x.in[i]]; l[i] = g.l[f][x.in[i]]; } eval(T[x.table], h, l, g.h[f][n], g.l[f][n]); }
    }
}
struct Work {
    vector<W> h, l; vector<int> at, q; int now = 0; vector<vector<int>> bucket;
    Work() : h(N.size()), l(N.size()), at(N.size(), 0), q(N.size(), 0), bucket(levels + 1) {}
    W run(const Good &g, const Fault &x) {
        vector<array<W, 2>> carry; vector<int> cs; W found = 0;
        for (int f = 0; f < K; f++) {
            now++; auto &gh = g.h[f], &gl = g.l[f]; vector<int> touched;
            auto wake = [&](int n) { for (int o : N[n].out) if (q[o] != now) { q[o] = now; bucket[N[o].level].push_back(o); } };
            auto set = [&](int n, W a, W b) { if (a == gh[n] && b == gl[n]) return; h[n] = a; l[n] = b; at[n] = now; touched.push_back(n); wake(n); };
            for (size_t i = 0; i < cs.size(); i++) if (!(cs[i] == x.node && x.pin < 0)) set(cs[i], carry[i][0], carry[i][1]);
            if (N[x.node].type != GATE) set(x.node, x.sa ? ~0ull : 0, x.sa ? 0 : ~0ull);
            else if (q[x.node] != now) { q[x.node] = now; bucket[N[x.node].level].push_back(x.node); }
            for (int lv = 0; lv <= levels; lv++) { auto &b = bucket[lv]; for (size_t j = 0; j < b.size(); j++) {
                int n = b[j]; W oh, ol; auto &c = N[n];
                if (n == x.node && x.pin < 0) { oh = x.sa ? ~0ull : 0; ol = ~oh; }
                else { W a[6], z[6]; for (size_t i = 0; i < c.in.size(); i++) { int m = c.in[i]; bool d = at[m] == now; a[i] = d ? h[m] : gh[m]; z[i] = d ? l[m] : gl[m]; }
                    if (n == x.node) { a[x.pin] = x.sa ? ~0ull : 0; z[x.pin] = ~a[x.pin]; } eval(T[c.table], a, z, oh, ol); }
                set(n, oh, ol); } b.clear(); }
            cs.clear(); carry.clear();
            for (int n : touched) { if (f == K - 1) { if (N[n].obs) found |= (gh[n] & l[n]) | (gl[n] & h[n]); } else for (int s : N[n].states) { cs.push_back(s); carry.push_back({h[n], l[n]}); } }
        }
        return found;
    }
};
// a plain CDCL solver: two watched literals, first unique implication point, activities, restarts. Literal: 2v (true), 2v+1 (false)
struct Sat {
    vector<vector<int>> cl; vector<vector<int>> w; vector<int8_t> val, phase, seen; vector<int> lev, why, trail, lim, heap, pos; vector<double> act; size_t head = 0; double inc = 1; bool ok = true;
    int var() { int v = val.size(); val.push_back(-1); phase.push_back(0); seen.push_back(0); lev.push_back(0); why.push_back(-1); act.push_back(0); pos.push_back(-1); w.emplace_back(); w.emplace_back(); push(v); return v; }
    int v(int l) { return val[l >> 1] < 0 ? -1 : val[l >> 1] ^ (l & 1); }
    bool less(int a, int b) { return act[a] > act[b]; }
    void up(int i) { int x = heap[i]; while (i && less(x, heap[(i-1)/2])) { heap[i] = heap[(i-1)/2]; pos[heap[i]] = i; i = (i-1)/2; } heap[i] = x; pos[x] = i; }
    void down(int i) { int x = heap[i], n = heap.size(); for (;;) { int c = 2*i+1; if (c >= n) break; if (c+1 < n && less(heap[c+1], heap[c])) c++; if (!less(heap[c], x)) break; heap[i] = heap[c]; pos[heap[i]] = i; i = c; } heap[i] = x; pos[x] = i; }
    void push(int x) { if (pos[x] >= 0) return; heap.push_back(x); pos[x] = heap.size() - 1; up(pos[x]); }
    int pop() { int x = heap[0]; pos[x] = -1; int y = heap.back(); heap.pop_back(); if (!heap.empty()) { heap[0] = y; pos[y] = 0; down(0); } return x; }
    void set(int l, int r) { val[l >> 1] = !(l & 1); lev[l >> 1] = lim.size(); why[l >> 1] = r; trail.push_back(l); }
    void add(vector<int> c) {                                            // before solve, at level 0
        if (!ok) return; sort(c.begin(), c.end()); c.erase(unique(c.begin(), c.end()), c.end()); vector<int> d;
        for (size_t i = 0; i < c.size(); i++) { if (i + 1 < c.size() && (c[i] ^ 1) == c[i+1]) return; if (v(c[i]) == 1) return; if (v(c[i]) < 0) d.push_back(c[i]); }
        if (d.empty()) ok = false; else if (d.size() == 1) { set(d[0], -1); if (prop() >= 0) ok = false; } else { w[d[0]].push_back(cl.size()); w[d[1]].push_back(cl.size()); cl.push_back(d); }
    }
    int prop() {
        while (head < trail.size()) { int f = trail[head++] ^ 1; auto &a = w[f]; size_t j = 0;
            for (size_t i = 0; i < a.size(); i++) { int ci = a[i]; auto &c = cl[ci]; if (c[0] == f) swap(c[0], c[1]);
                if (v(c[0]) == 1) { a[j++] = ci; continue; } bool moved = false;
                for (size_t k = 2; k < c.size(); k++) if (v(c[k]) != 0) { swap(c[1], c[k]); w[c[1]].push_back(ci); moved = true; break; }
                if (moved) continue; a[j++] = ci;
                if (v(c[0]) == 0) { for (i++; i < a.size(); i++) a[j++] = a[i]; a.resize(j); return ci; } set(c[0], ci); } a.resize(j); }
        return -1;
    }
    void bump(int x) { if ((act[x] += inc) > 1e100) { for (auto &y : act) y *= 1e-100; inc *= 1e-100; } if (pos[x] >= 0) up(pos[x]); }
    void undo(int d) { if ((int)lim.size() <= d) return; for (int i = trail.size() - 1; i >= lim[d]; i--) { int x = trail[i] >> 1; phase[x] = val[x]; val[x] = -1; push(x); } trail.resize(lim[d]); lim.resize(d); head = trail.size(); }
    long conflicts = 0; int solve(long most) {                                               // 1 found, 0 impossible, -1 given up
        if (!ok) return 0; long conf = 0, next = 100; double mul = 100;
        for (;;) { int c = prop();
            if (c >= 0) { if (lim.empty()) return 0; conflicts++; if (++conf > most) return -1;
                vector<int> learnt{0}; int open = 0, i = trail.size() - 1, p = -1, back = 0;
                do { for (int l : cl[c]) if (l != p && !seen[l >> 1] && lev[l >> 1] > 0) { seen[l >> 1] = 1; bump(l >> 1); if (lev[l >> 1] == (int)lim.size()) open++; else learnt.push_back(l); }
                    while (!seen[trail[i] >> 1]) i--; p = trail[i--]; c = why[p >> 1]; seen[p >> 1] = 0; } while (--open);
                learnt[0] = p ^ 1; for (size_t k = 1; k < learnt.size(); k++) { seen[learnt[k] >> 1] = 0; if (lev[learnt[k] >> 1] > back) { back = lev[learnt[k] >> 1]; swap(learnt[1], learnt[k]); } }
                undo(back); if (learnt.size() == 1) set(learnt[0], -1); else { w[learnt[0]].push_back(cl.size()); w[learnt[1]].push_back(cl.size()); cl.push_back(learnt); set(learnt[0], cl.size() - 1); }
                inc *= 1.05; continue; }
            if (conf >= next) { mul *= 1.3; next = conf + (long)mul; undo(0); continue; }
            int x = -1; while (!heap.empty()) { x = pop(); if (val[x] < 0) break; x = -1; } if (x < 0) return 1;
            lim.push_back(trail.size()); set(2 * x + !phase[x], -1); }
    }
};
struct Question {                                                        // is there a pattern that shows fault x?
    Sat s; int one; map<pair<int, int>, array<int, 2>> memo[2]; map<int, int> var_of; vector<vector<char>> hit; const Fault &x; vector<vector<int>> *dump;
    void add(vector<int> c) { if (dump) dump->push_back(c); s.add(c); }
    Question(const Fault &x, vector<vector<int>> *d) : x(x), dump(d) { one = 2 * s.var(); add({one});
        hit.assign(K, vector<char>(N.size(), 0));
        for (int f = 0; f < K; f++) { vector<int> st{x.node}; hit[f][x.node] = 1; if (f) for (size_t n = 0; n < N.size(); n++) if (N[n].type == STATE && hit[f-1][N[n].next] && !hit[f][n]) { hit[f][n] = 1; st.push_back(n); }
            while (!st.empty()) { int n = st.back(); st.pop_back(); for (int o : N[n].out) if (!hit[f][o]) { hit[f][o] = 1; st.push_back(o); } } } }
    const array<int, 2> *have(int bad, int f, int n) { if (bad && !hit[f][n]) bad = 0; auto i = memo[bad].find({f, n}); return i == memo[bad].end() ? nullptr : &i->second; }
    array<int, 2> get(int bad0, int f0, int n0) {
        vector<array<int, 3>> st{{bad0, f0, n0}};
        while (!st.empty()) { auto [bad, f, n] = st.back(); if (bad && !hit[f][n]) bad = 0; if (have(bad, f, n)) { st.pop_back(); continue; } auto &c = N[n]; array<int, 2> r;
            if (bad && n == x.node && x.pin < 0) r = x.sa ? array<int, 2>{one, one ^ 1} : array<int, 2>{one ^ 1, one};
            else if (c.type == IN || (c.type == STATE && f == 0)) { if (c.type == STATE && !c.scan) r = {one ^ 1, one ^ 1}; else { auto i = var_of.find(n); int v = i == var_of.end() ? var_of[n] = s.var() : i->second; r = {2 * v, 2 * v + 1}; } }
            else if (c.type == STATE) { auto p = have(bad, f - 1, c.next); if (!p) { st.push_back({bad, f - 1, c.next}); continue; } r = *p; }
            else { bool wait = false; array<int, 2> in[6]; for (size_t i = 0; i < c.in.size(); i++) { if (bad && n == x.node && (int)i == x.pin) { in[i] = x.sa ? array<int, 2>{one, one ^ 1} : array<int, 2>{one ^ 1, one}; continue; }
                    auto p = have(bad, f, c.in[i]); if (!p) { st.push_back({bad, f, c.in[i]}); wait = true; } else in[i] = *p; }
                if (wait) continue; auto &t = T[c.table]; r = {2 * s.var(), 0}; r[1] = 2 * s.var(); add({r[0] ^ 1, r[1] ^ 1});
                // it is 1 only if every cube of the complement has an input known to be against it; and the other way round
                for (int k = 0; k < 2; k++) for (auto &q : k ? t.on : t.off) { vector<int> cl{r[k] ^ 1}; for (int i = 0; i < t.k; i++) if (q.care >> i & 1) cl.push_back((q.val >> i & 1) ? in[i][1] : in[i][0]); add(cl); } }
            memo[bad][{f, n}] = r; st.pop_back(); }
        return *have(bad0, f0, n0);
    }
    // the difference travels: a place that carries it (known 1 against known 0) hands it to a gate behind it, or is compared. Nothing is lost by asking for
    // that: an output that is 1 without the fault and 0 with it has two cubes that contradict each other in one input, and that input differs in the same way
    int ask(long most) {
        map<pair<int, int>, int> act; vector<pair<int, int>> st; vector<int> any;
        auto carry = [&](int f, int n) { auto i = act.find({f, n}); if (i != act.end()) return i->second; int l = 2 * s.var(); act[{f, n}] = l; st.push_back({f, n}); return l; };
        for (int f = 0; f < K; f++) any.push_back(carry(f, x.node));
        add(any);
        while (!st.empty()) { auto [f, n] = st.back(); st.pop_back(); int l = act[{f, n}]; auto g = get(0, f, n), b = get(1, f, n);
            add({l ^ 1, g[0], g[1]}); add({l ^ 1, g[0] ^ 1, b[1]}); add({l ^ 1, g[1] ^ 1, b[0]});
            if (f == K - 1 && N[n].obs) continue;
            vector<int> c{l ^ 1}; for (int o : N[n].out) c.push_back(carry(f, o));
            if (f < K - 1) for (int o : N[n].states) c.push_back(carry(f + 1, o));
            add(c); }
        return s.solve(most); }
};
int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "scan_atpg <model> <out prefix> [-k captures] [-seed n] [-conflicts n] [-dump n]\n"); return 2; }
    long seed = 1, most = 200000; int dumps = 0; for (int i = 3; i + 1 < argc; i += 2) { string a = argv[i]; long v = atol(argv[i+1]); if (a == "-k") K = v; else if (a == "-seed") seed = v; else if (a == "-conflicts") most = v; else if (a == "-dump") dumps = v; else return 2; }
    ifstream f(argv[1]); string op; map<pair<int, uint64_t>, int> tid;
    while (f >> op) {
        if (op == "I") { N.push_back({IN}); N.back().obs = false; } else if (op == "S") { Node n{STATE}; f >> n.scan; N.push_back(n); }
        else if (op == "G") { Node n{GATE}; int k; uint64_t tt; f >> k; n.in.resize(k); for (auto &x : n.in) f >> x; f >> hex >> tt >> dec; auto key = make_pair(k, tt); if (!tid.count(key)) { tid[key] = T.size(); uint64_t m = k == 6 ? ~0ull : (1ull << (1 << k)) - 1; T.push_back({k, primes(k, tt & m), primes(k, ~tt & m)}); } n.table = tid[key]; N.push_back(n); }
        else if (op == "O") { int n; f >> n; N[n].obs = true; } else if (op == "N") { int s, n; f >> s >> n; N[s].next = n; N[n].states.push_back(s); if (N[s].scan) N[n].obs = true; }
        else if (op == "F") { Fault x; f >> x.node >> x.pin >> x.sa >> x.name; F.push_back(x); } else { cerr << "model: " << op << "\n"; return 2; }
    }
    for (size_t n = 0; n < N.size(); n++) { auto &x = N[n]; if (x.type == GATE) { for (int i : x.in) { if (i >= (int)n) { cerr << "model: not in order\n"; return 2; } x.level = max(x.level, N[i].level + 1); N[i].out.push_back(n); } levels = max(levels, x.level); order_.push_back(n); } else if (x.type == IN || x.scan) free_.push_back(n); if (x.type == STATE && x.next < 0) { cerr << "model: state without next\n"; return 2; } }
    printf("model: %zu nodes, %zu free bits a pattern, %zu faults, %d captures\n", N.size(), free_.size(), F.size(), K); fflush(stdout);
    mt19937_64 rng(seed); int nt = omp_get_max_threads(); vector<Work> work(nt); vector<vector<char>> kept; size_t P = free_.size();
    // simulate the faults of `which` on up to 64 patterns; each found one goes to the first pattern that shows it. Returns the patterns used
    auto drop = [&](const vector<W> &pat, int count, vector<int> &which, bool mark) { Good g; simulate(pat, g); W mask = count == 64 ? ~0ull : (1ull << count) - 1, used = 0; vector<W> r(which.size());
        #pragma omp parallel for schedule(dynamic, 64)
        for (size_t i = 0; i < which.size(); i++) r[i] = work[omp_get_thread_num()].run(g, F[which[i]]) & mask;
        vector<int> left; for (size_t i = 0; i < which.size(); i++) if (r[i]) { used |= r[i] & -r[i]; if (mark) F[which[i]].st = 1; } else left.push_back(which[i]); which = left; return used; };
    auto keep = [&](const vector<W> &pat, W used) { for (int b = 0; b < 64; b++) if (used >> b & 1) { vector<char> p(P); for (size_t i = 0; i < P; i++) p[i] = pat[i] >> b & 1; kept.push_back(p); } };
    vector<int> open(F.size()); for (size_t i = 0; i < F.size(); i++) open[i] = i;
    int blocks = 0; for (int dry = 0; dry < 12 && !open.empty() && blocks < 4000; blocks++) { vector<W> pat(P); for (auto &x : pat) x = rng(); size_t b = open.size(); keep(pat, drop(pat, 64, open, true)); dry = (b - open.size()) * 2000 < b ? dry + 1 : 0; }
    printf("random: %d patterns, %zu of %zu faults found, %zu patterns kept\n", blocks * 64, F.size() - open.size(), F.size(), kept.size()); fflush(stdout);
    size_t done = 0; long wrong = 0, asked = 0, conf = 0; int dumped = 0; double t0 = omp_get_wtime(), said = t0;
    while (done < open.size()) {
        size_t n = min<size_t>(64, open.size() - done); vector<int> r(n); vector<map<int, int>> sol(n);
        #pragma omp parallel for schedule(dynamic, 1)
        for (size_t i = 0; i < n; i++) { vector<vector<int>> dm; bool want = dumps > 0; Question q(F[open[done + i]], want ? &dm : nullptr); r[i] = q.ask(most);
            #pragma omp atomic
            conf += q.s.conflicts;
            if (r[i] == 1) for (auto &v : q.var_of) sol[i][v.first] = q.s.val[v.second];
            if (r[i] == 0 && want) {
                #pragma omp critical
                if (dumped < dumps) { ofstream o(string(argv[2]) + ".unsat" + to_string(dumped++) + ".cnf"); o << "p cnf " << q.s.val.size() << " " << dm.size() << "\n"; for (auto &c : dm) { for (int l : c) o << ((l & 1) ? -(l / 2 + 1) : l / 2 + 1) << " "; o << "0\n"; } } } }
        vector<W> pat(P); for (auto &x : pat) x = rng(); vector<int> target, rest(open.begin() + done + n, open.end()); int c = 0; vector<int> all;
        for (size_t i = 0; i < n; i++) { int id = open[done + i]; if (r[i] == 1) { for (size_t k = 0; k < P; k++) { auto it = sol[i].find(free_[k]); if (it != sol[i].end()) pat[k] = (pat[k] & ~(1ull << c)) | ((W)it->second << c); } c++; target.push_back(id); } else F[id].st = r[i] == 0 ? 2 : 3; }
        if (c) { all = target; all.insert(all.end(), rest.begin(), rest.end()); W u = drop(pat, c, all, true); keep(pat, u); for (int t : target) if (!F[t].st) { wrong++; F[t].st = 3; } vector<int> nr; for (int t : rest) if (!F[t].st) nr.push_back(t); rest = nr; }
        open = rest; done = 0; asked += n;
        if (omp_get_wtime() - said > 20 || open.empty()) { said = omp_get_wtime(); long u = 0, g = 0; for (auto &x : F) { u += x.st == 2; g += x.st == 3; } printf("solver: %ld asked, %zu left, %ld untestable, %ld given up, %zu patterns, %ld conflicts, %.0f s\n", asked, open.size(), u, g, kept.size(), conf, said - t0); fflush(stdout); }
        if (open.empty()) break;
    }
    if (wrong) { printf("ERROR: %ld patterns of the solver do not show their fault in the simulator\n", wrong); return 1; }
    // patterns that others make superfluous: again from the last to the first, then in random orders
    size_t was = kept.size(); for (int round = 0; round < 6; round++) { if (round == 0) reverse(kept.begin(), kept.end()); else if (round % 2) reverse(kept.begin(), kept.end()); else shuffle(kept.begin(), kept.end(), rng);
        vector<int> all; for (size_t i = 0; i < F.size(); i++) if (F[i].st == 1) all.push_back(i); vector<vector<char>> old; old.swap(kept);
        for (size_t b = 0; b < old.size() && !all.empty(); b += 64) { int c = min<size_t>(64, old.size() - b); vector<W> pat(P, 0); for (int i = 0; i < c; i++) for (size_t k = 0; k < P; k++) pat[k] |= (W)old[b + i][k] << i; keep(pat, drop(pat, c, all, false)); }
        if (!all.empty()) { printf("ERROR: %zu faults lost while patterns were taken out\n", all.size()); return 1; } }
    long n[4] = {0}; for (auto &x : F) n[x.st]++; if (n[0]) { printf("ERROR: %ld faults without an answer\n", n[0]); return 1; }
    printf("result: faults %zu found %ld untestable %ld given_up %ld patterns %zu (before %zu)\n", F.size(), n[1], n[2], n[3], kept.size(), was);
    ofstream o(string(argv[2]) + ".faults"); for (auto &x : F) o << x.name << " sa" << x.sa << " " << (x.st == 1 ? "found" : x.st == 2 ? "untestable" : "given_up") << "\n";
    // each pattern: what goes in (free bits), what is expected after the last capture (compared nodes; x: unknown)
    ofstream p(string(argv[2]) + ".patterns"); p << "in"; for (int i : free_) p << " " << i; p << "\nout"; vector<int> ob; for (size_t i = 0; i < N.size(); i++) if (N[i].obs) { ob.push_back(i); p << " " << i; } p << "\n";
    for (size_t b = 0; b < kept.size(); b += 64) { int c = min<size_t>(64, kept.size() - b); vector<W> pat(P, 0); for (int i = 0; i < c; i++) for (size_t k = 0; k < P; k++) pat[k] |= (W)kept[b + i][k] << i; Good g; simulate(pat, g);
        for (int i = 0; i < c; i++) { for (size_t k = 0; k < P; k++) p << int(kept[b + i][k]); p << " "; for (int k : ob) p << ((g.h[K-1][k] >> i & 1) ? '1' : (g.l[K-1][k] >> i & 1) ? '0' : 'x'); p << "\n"; } }
    return 0;
}
