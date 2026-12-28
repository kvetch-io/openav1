// cache_replay: a cache in front of the reference fetchers, replayed over recorded requests (tb/rf_trace.sv, K60-281, docs/ref-cache.md).
//   g++ -O2 -std=c++17 -o cache_replay tools/cache_replay.cpp
//   cache_replay hits <dir> [key=value ..]    counts alone, in the order each fetcher asks (exact: a look-up decides at the request, so
//                                             the memory's timing cannot change it)
//   cache_replay time <dir> [key=value ..]    the fetchers, the caches and one DRAM in clocks: the frame's length against the recorded one's
// Keys: kb (a port), ways (0 = fully associative), repl lru|plru|fifo|rand|nru, idx mod|xor|xor3|hi<n>|ad<n>|ro<n>|x<n>_<n>.. (each >> n folded in; the RTL: hi14, fold = 1 x5_12_18_24) (line bits from n on folded in; mod: none), line (bytes), stride (re-lay the pictures with
// rows that many bytes apart; 0 = as recorded), cstride (chroma rows so far apart; without it half of stride), place=host (the planes one behind the other, a picture each 16 MB, as a host lays them; the recordings have 512 MB between planes), base (<seed>: every plane at a random place), part (1: the recording is not finished), mem today|lp5|lp4x|shared|<lat clocks>, ring, tagp (1: a miss takes the tag memory another clock), lh (clocks a
// look-up and a hit take), len (the recorded frame's clocks), rel (how a writer's wait is carried over), acc.
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>
#include <deque>
#include <map>
#include <list>
#include <unordered_map>
#include <algorithm>
#include <functional>
#include <glob.h>
using namespace std;
typedef uint64_t u64; typedef int64_t i64;

struct Row { i64 alloc, ready, take, end; u64 addr; int beats, stall, req; };
struct Req { i64 acc; u64 base, stride; int x0, y0, w, h, lo, hi, trim; int r0, r1; };
struct Port { vector<Row> rows; vector<Req> reqs; };

static map<string, string> K;
static string ks(const char* k, const char* d) { auto i = K.find(k); return i == K.end() ? d : i->second; }
static i64 ki(const char* k, i64 d) { auto i = K.find(k); return i == K.end() ? d : atoll(i->second.c_str()); }

static Port load(const string& pat) {
    glob_t g; Port p;
    if (glob(pat.c_str(), 0, 0, &g) || g.gl_pathc != 1) { fprintf(stderr, "%zu files for %s\n", (size_t)g.gl_pathc, pat.c_str()); exit(2); }
    string cmd = string(g.gl_pathv[0]); bool gz = cmd.size() > 3 && cmd.substr(cmd.size() - 3) == ".gz";
    FILE* f = gz ? popen(("gzip -dc '" + cmd + "'").c_str(), "r") : fopen(cmd.c_str(), "r");
    char l[256];
    while (fgets(l, sizeof l, f)) {
        if (l[0] == 'Q') {
            Req q; unsigned x, y, w, h, lo, hi, tr; unsigned long long b, s; long long c;
            if (sscanf(l + 2, "%lld %llx %llx %x %x %x %x %x %x %x", &c, &b, &s, &x, &y, &w, &h, &lo, &hi, &tr) != 10) { fprintf(stderr, "bad line %s", l); exit(2); }
            q.acc = c; q.base = b; q.stride = s; q.x0 = (int)(x << 15) >> 15; q.y0 = (int)(y << 15) >> 15; q.w = w; q.h = h; q.lo = lo; q.hi = hi ? hi : h + 7; q.trim = tr;
            if (q.hi > q.lo) p.reqs.push_back(q);
        } else {
            Row r; long long a, b, c, d; unsigned long long ad;
            if (sscanf(l + 2, "%lld %lld %lld %lld %llx %d %d", &a, &b, &c, &d, &ad, &r.beats, &r.stall) != 7) { fprintf(stderr, "bad line %s", l); exit(2); }
            r.alloc = a; r.ready = b; r.take = c; r.end = d; r.addr = ad; p.rows.push_back(r);
        }
    }
    if (gz) pclose(f); else fclose(f);
    size_t k = 0;
    for (size_t i = 0; i < p.reqs.size(); i++) {
        Req& q = p.reqs[i]; q.r0 = k; k += q.hi - q.lo; q.r1 = k;
        for (int r = q.r0; r < q.r1 && r < (int)p.rows.size(); r++) p.rows[r].req = i;
    }
    if (ki("part", 0)) { while (!p.reqs.empty() && p.reqs.back().r1 > (int)p.rows.size()) p.reqs.pop_back(); k = p.reqs.empty() ? 0 : p.reqs.back().r1; p.rows.resize(k); }   // a run that is not finished
    if (k != p.rows.size()) { fprintf(stderr, "%s: %zu rows, the requests name %zu\n", cmd.c_str(), p.rows.size(), k); exit(2); }
    return p;
}

// Pictures laid out again with another distance between rows: the plane's own base stays (planes are far enough apart for strides below 8192)
static void relay(Port& p, u64 stride) {
    for (auto& r : p.rows) { Req& q = p.reqs[r.req]; u64 o = r.addr - q.base; u64 st = q.stride; bool chroma = st < 3000; u64 ns = chroma ? (ki("cstride", 0) ? ki("cstride", 0) : stride / 2) : stride; r.addr = q.base + (o / st) * ns + o % st; }
}

// Planes behind each other: base number 8 + 3 j is a picture's luma (512 MB between bases), its chroma planes follow
static void behind(Port* p) {
    u64 lu = ki("stride", 4992), ch = ki("cstride", ki("stride", 0) ? ki("stride", 0) / 2 : 2624), pic = (lu * 2160 + 2 * ch * 1080 + (1 << 24) - 1) >> 24 << 24;
    for (int k = 0; k < 2; k++) for (auto& r : p[k].rows) { u64 b = p[k].reqs[r.req].base, n = (b >> 29) - 8, w = n % 3; r.addr += 0x100000000ull + n / 3 * pic + (w ? lu * 2160 + (w - 1) * ch * 1080 : 0) - b; }
}

// Every plane at another place: a random multiple of 4 KB below 64 MB added to each base
static void rebase(Port* p, int seed) {
    map<u64, u64> to; u64 x = 0x9E3779B97F4A7C15ull * (seed + 1);
    for (int k = 0; k < 2; k++) for (auto& q : p[k].reqs) if (!to.count(q.base)) to[q.base] = 0;
    for (auto& b : to) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; b.second = (x % 16384) * 4096; }
    for (int k = 0; k < 2; k++) for (auto& w : p[k].rows) w.addr += to[p[k].reqs[w.req].base];
}

struct Cache {                                               // one a port; look-ups in order, a miss takes its line at once
    int sets, ways, lineb; string repl, idx; int sb;
    struct W { u64 tag = ~0ull; u64 used = 0; };
    vector<W> w; vector<uint32_t> tree; u64 now = 0, looks = 0, hits = 0; uint32_t rng = 12345;
    // fully associative: a list
    list<u64> l; unordered_map<u64, list<u64>::iterator> m; size_t cap = 0;
    void init(int kb, int wy, int line, string rp, string ix) {
        lineb = line; ways = wy; repl = rp; idx = ix;
        int n = kb * 1024 / line; cap = n;
        if (wy == 0) return;
        sets = n / wy; sb = 0; while ((1 << sb) < sets) sb++;
        if ((1 << sb) != sets) { fprintf(stderr, "sets %d: no power of two\n", sets); exit(2); }
        w.resize(n); tree.assign(sets, 0);
    }
    u64 set_of(u64 L) {
        if (idx == "mod") return L & (sets - 1);
        if (idx.substr(0, 2) == "hi") { int n = atoi(idx.c_str() + 2); return (L ^ (L >> n) ^ (L >> (n + sb)) ^ (L >> (n + 2 * sb))) & (sets - 1); }
        if (idx.substr(0, 2) == "ad") { int n = atoi(idx.c_str() + 2); return (L + (L >> n) * 5) & (sets - 1); }   // the picture's megabyte moves the sets
        if (idx.substr(0, 2) == "ro") { int n = atoi(idx.c_str() + 2); return (L + (L >> n)) & (sets - 1); }
        if (idx[0] == 'x' && isdigit(idx[1])) { u64 x = L; for (const char* c = idx.c_str(); c; c = strchr(c + 1, '_')) x ^= L >> atoi(c + 1); return x & (sets - 1); }
        if (idx == "xor") return (L ^ (L >> sb)) & (sets - 1);
        return (L ^ (L >> sb) ^ (L >> 2 * sb)) & (sets - 1);
    }
    bool look(u64 addr) {
        u64 L = addr / lineb; looks++; now++;
        if (ways == 0) {
            auto i = m.find(L);
            if (i != m.end()) { l.splice(l.begin(), l, i->second); hits++; return true; }
            l.push_front(L); m[L] = l.begin();
            if (l.size() > cap) { m.erase(l.back()); l.pop_back(); }
            return false;
        }
        int s = set_of(L); W* v = &w[s * ways];
        int k = -1; for (int i = 0; i < ways; i++) if (v[i].tag == L) k = i;
        bool hit = k >= 0; hits += hit;
        if (!hit) {
            for (int i = 0; i < ways && k < 0; i++) if (v[i].tag == ~0ull) k = i;
            if (k < 0) {
                if (repl == "plru") { int n = 1; while (n < ways) n = 2 * n + ((tree[s] >> n) & 1); k = n - ways; }
                else if (repl == "nru") { for (int i = 0; i < ways && k < 0; i++) if (!(tree[s] >> i & 1)) k = i; if (k < 0) k = 0; }
                else if (repl == "rand") { rng = (rng >> 1) ^ (-(rng & 1) & 0xD0000001u); k = rng % ways; }
                else { k = 0; for (int i = 1; i < ways; i++) if (v[i].used < v[k].used) k = i; }
            }
            v[k].tag = L; v[k].used = now;
        }
        if (repl == "lru") v[k].used = now;
        if (repl == "plru") { int n = k + ways; while (n > 1) { int p = n / 2; if (n & 1) tree[s] &= ~(1u << p); else tree[s] |= 1u << p; n = p; } }
        if (repl == "nru") { tree[s] |= 1u << k; if (tree[s] == (1u << ways) - 1) tree[s] = 1u << k; }
        return hit;
    }
};

// ---------------------------------------------------------------- tb/dram_model.py, line for line
struct Prof { double mhz, rate; int ch, banks, page; double rl, wl, trcd, trp, tras, trrd, tfaw, twtr, trfc, trefi, fix, jit, bg; int win, wbuf; };
static Prof profile(const string& n) {
    Prof lp4{330, 8.533, 2, 8, 2048, 18.9, 8.4, 18, 18, 42, 7.5, 30, 10, 280, 3904, 60, 0, 0, 32, 32};
    if (n == "lp4x") return lp4;
    if (n == "shared") { lp4.fix = 105; lp4.jit = 20; lp4.bg = 5.1; return lp4; }
    if (n == "lp5") return Prof{330, 12.8, 2, 16, 2048, 21.3, 11.3, 18, 18, 42, 5, 20, 10, 210, 3906, 60, 0, 0, 32, 32};
    double fix = n == "today" ? 97 : atof(n.c_str()) * 1000 / 330;
    return Prof{330, 1e6, 1, 1 << 20, 1 << 30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1e12, fix, 0, 0, 64, 64};
}
struct Acc { double arr; int bank; i64 row; bool wr; int port; i64 tok; };   // port -1: the others in the SoC; -2: writes and state reads of ours
struct Dram;
struct Chan {
    Prof* p; deque<Acc> rq, wq; vector<i64> open; vector<double> rdy, act, used; double acts[4]; int ap = 0; double fr = 0, block = 0, ref; bool drain = false, lastwr = false; double busy = 0; u64 acc = 0, actn = 0;
    vector<int> cl; int cs = 0;
    void init(Prof* q, int k) { p = q; open.assign(q->banks > 64 ? 1 : q->banks, -1); rdy.assign(open.size(), 0); act.assign(open.size(), -1e9); used.assign(open.size(), 0); cl.assign(open.size(), 0); for (double& a : acts) a = -1e9; ref = q->trefi * (0.5 + 0.5 * k); }
    void serve(double t, double t1, Dram& d);
};
struct Dram {
    Prof p; double t = 0, tck; vector<Chan> ch; deque<pair<int, Acc>> in; vector<deque<double>*> dn; double owed = 0; int bgout = 0, wout = 0; u64 rng = 88172645463325252ull; u64 ours = 0, others = 0;
    vector<double> done[2];                                  // per port: token -> when back
    double rnd() { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return (rng >> 11) * (1.0 / 9007199254740992.0); }
    void init(const string& n) { p = profile(n); tck = 1000 / p.mhz; ch.resize(p.ch); for (int k = 0; k < p.ch; k++) ch[k].init(&p, k); }
    void place(u64 a, int& k, int& b, i64& r) {
        if (p.ch == 2) { k = (a >> 8 ^ a >> 13) & 1; a = (a >> 9) << 8 | (a & 255); } else k = 0;
        u64 pg = a / p.page; int nb = p.banks; b = (pg ^ pg / nb) % nb; r = pg / nb;
        if (nb > 64) b = 0, r = 0;
    }
    void add(u64 a, bool wr, int port, i64 tok) {
        double arr = t + p.fix / 2 + (p.jit ? rnd() * p.jit : 0);
        if (!in.empty() && in.back().second.arr > arr) arr = in.back().second.arr;
        int k, b; i64 r; place(a, k, b, r); in.push_back({k, Acc{arr, b, r, wr, port, tok}}); ours += 64; if (wr) wout++;
    }
    i64 read(int port, u64 a) { done[port].push_back(1e300); i64 k = done[port].size() - 1; add(a, false, port, k); return k; }
    void back(const Acc& a, double e) { if (a.port == -1) { bgout--; return; } if (a.wr) { wout--; return; } if (a.port >= 0) done[a.port][a.tok] = e + p.rl + p.fix / 2; }
    void tick() {
        double t1 = t + tck;
        if (p.bg) {
            owed = min(owed + p.bg * tck, 4096.0);
            while (owed >= 256 && bgout < 64) {
                owed -= 256; others += 256; u64 a = 0x200000000ull + 256 * (u64)(rnd() * (1 << 22)); bool wr = rnd() < 1.0 / 3;
                for (int i = 0; i < 4; i++) { int k, b; i64 r; place(a + 64 * i, k, b, r); (wr ? ch[k].wq : ch[k].rq).push_back(Acc{t, b, r, wr, -1, 0}); bgout++; }
            }
        }
        while (!in.empty() && in.front().second.arr < t1) { auto& q = in.front(); (q.second.wr ? ch[q.first].wq : ch[q.first].rq).push_back(q.second); in.pop_front(); }
        for (auto& c : ch) if (!c.rq.empty() || !c.wq.empty() || t >= c.ref) c.serve(t, t1, *this);
        t = t1;
    }
};
void Chan::serve(double t, double t1, Dram& d) {
    const Prof& P = *p;
    if (t >= ref && fr < t1) { block = max(t, fr) + P.trfc; ref += P.trefi; fill(open.begin(), open.end(), -1); }
    if (block > t) { if (block >= t1) return; t = block; }
    while (fr < t1) {
        int nw = wq.size();
        if (drain) drain = nw > 0 && (nw > P.wbuf / 8 || rq.empty()); else if (nw >= P.wbuf / 2 || (nw && rq.empty())) drain = true;
        deque<Acc>& q = drain ? wq : rq; if (q.empty()) return;
        int n = min((int)q.size(), P.win), bi = -1; cs++;
        for (int i = 0; i < n; i++) {
            Acc& a = q[i]; int b = a.bank;
            if (open[b] == a.row) { if (rdy[b] < t1 && bi < 0) bi = i; cl[b] = cs; }
            else if (cl[b] != cs) {
                cl[b] = cs;
                double ta = max(max(t, acts[(ap + 3) & 3] + P.trrd), acts[ap] + P.tfaw);
                if (open[b] >= 0) ta = max(ta, max(act[b] + P.tras + P.trp, used[b] + P.trp));
                if (ta < t1) { acts[ap] = ta; ap = (ap + 1) & 3; actn++; act[b] = ta; open[b] = a.row; rdy[b] = ta + P.trcd; if (rdy[b] < t1 && bi < 0) bi = i; }
            }
        }
        if (bi < 0) return;
        Acc a = q[bi];
        double st = max(max(fr, rdy[a.bank]), t);
        if (a.wr != lastwr) { double gap = lastwr ? P.wl + P.twtr : max(0.0, P.rl - P.wl + 2); st = max(st, fr + gap); lastwr = a.wr; }
        double e = st + 64 / P.rate; fr = e; used[a.bank] = e; busy += 64 / P.rate; acc++;
        q.erase(q.begin() + bi); d.back(a, e);
    }
}

int main(int argc, char** argv) {
    if (argc < 3) { fprintf(stderr, "cache_replay hits|time <dir> [key=value ..]\n"); return 2; }
    string mode = argv[1], dir = argv[2];
    if (mode == "dram") {                                    // the port of dram_model.py alone: rows of two beats from two fetchers, <dir> = profile
        for (int fl : {16, 32}) {
            Dram D; D.init(dir); u64 base[2] = {0x100000000ull, 0x110000000ull}, k[2] = {0, 0}, h[2] = {0, 0}; u64 n = 0; i64 t = 0;
            for (; n < 20000; t++) {
                for (int q = 0; q < 2; q++) {
                    if (h[q] < k[q] && D.done[q][h[q]] <= D.t) { h[q]++; n++; }
                    if (k[q] - h[q] < (u64)fl) { D.read(q, base[q] + k[q] / 2 * 4928 + k[q] % 2 * 64); k[q]++; }
                }
                D.tick();
            }
            printf("%s %d %.1f\n", dir.c_str(), fl, n * 64.0 / t);
        }
        return 0;
    }
    for (int i = 3; i < argc; i++) { char* e = strchr(argv[i], '='); if (!e) { fprintf(stderr, "key=value: %s\n", argv[i]); return 2; } K[string(argv[i], e - argv[i])] = e + 1; }
    Port P[2] = {load(dir + "/rf_trace_*u_lb*"), load(dir + "/rf_trace_*g_inter.u_rf*")};
    swap(P[0], P[1]);                                        // 0: reconstruction's own fetcher (luma), 1: the chroma lane's
    int kb = ki("kb", 0), ways = ki("ways", 4), line = ki("line", 64); string repl = ks("repl", "lru"), idx = ks("idx", "mod");
    if (ki("stride", 0)) for (auto& p : P) relay(p, ki("stride", 0));
    if (ks("place", "") == string("host")) behind(P);
    if (ki("base", 0)) rebase(P, ki("base", 0));
    Cache C[2]; for (auto& c : C) if (kb) c.init(kb, ways, line, repl, idx);
    string tag; for (int i = 3; i < argc; i++) tag += string(argv[i]) + " ";
    if (mode == "hits") {
        u64 beats = 0, dram = 0;
        for (int k = 0; k < 2; k++) for (auto& r : P[k].rows) for (int b = 0; b < r.beats; b++) { beats++; bool h = kb && C[k].look(r.addr + 64 * b); if (!h) dram += line / 64; }
        printf("%s: %sbeats %llu hits %llu (luma %.3f chroma %.3f) to DRAM %.4f\n", dir.c_str(), tag.c_str(), (unsigned long long)beats, (unsigned long long)(C[0].hits + C[1].hits),
               (double)C[0].hits / max<u64>(1, C[0].looks), (double)C[1].hits / max<u64>(1, C[1].looks), (double)dram / beats);
        return 0;
    }
    // ------------------------------------------------------------ time
    Dram D; D.init(ks("mem", "today"));
    int ring = ki("ring", 16), lh = ki("lh", 4), tagp = ki("tagp", 0), am = ki("acc", 0), rel = ki("rel", 2), idl = ki("idle", 4);
    i64 len = ki("len", 0);
    struct Beat { bool hit; i64 tok; i64 at; int row; bool last; };
    struct S {
        size_t rq = 0; size_t row = 0; int beat = 0; bool in_req = false; i64 a_free = 0;      // address side
        deque<Beat> q; size_t w_row = 0; i64 w_end = -1; bool w_on = false;                      // writer
        size_t ends = 0; vector<i64> ready, end, acc, last, adone; u64 occ = 0, busy = 0;
    } s[2];
    size_t total = P[0].rows.size() + P[1].rows.size();
    // The event an accept waits for: the latest of a set of earlier events in the recording, and how long after it the accept came
    struct Trig { int port, kind; size_t i; i64 lag; };       // kind 0: end of request i; 1: accept of request i; 2: none (absolute from start)
    vector<Trig> T[2];
    struct Ev { i64 t; int port, kind; size_t i; };
    vector<Ev> ev;
    for (int k = 0; k < 2; k++) for (size_t i = 0; i < P[k].reqs.size(); i++) { ev.push_back({P[k].rows[P[k].reqs[i].r1 - 1].end, k, 0, i}); ev.push_back({P[k].reqs[i].acc, k, 1, i}); if (am >= 4) ev.push_back({P[k].rows[P[k].reqs[i].r1 - 1].alloc + 1, k, 3, i}); }
    sort(ev.begin(), ev.end(), [](const Ev& a, const Ev& b) { return a.t < b.t; });
    for (int k = 0; k < 2; k++) {
        size_t e = 0;
        for (size_t i = 0; i < P[k].reqs.size(); i++) {
            i64 a = P[k].reqs[i].acc; while (e < ev.size() && ev[e].t < a) e++;
            Trig g{0, 2, 0, a};
            for (size_t j = e; j-- > 0;) {                    // the latest event that may be the cause
                const Ev& v = ev[j];
                if (am == 1 && v.port != k) continue;         // own port only
                if (am == 2 && v.kind == 0 && v.port == k && v.i + 2 > i) continue;
                if ((am == 3 || am == 4) && v.kind == 0) continue;         // accepts only (4: and the end of the own address side's last request)
                if (am >= 4 && v.kind == 3 && v.port != k) continue;
                if (am == 5 && v.kind == 0 && (v.port != k || v.i + ki("back", 3) > i)) continue;   // the run queue: the patch of `back` requests before
                if (am == 6 && v.port != k) continue;
                if (am == 6 && v.kind == 0 && v.i + ki("back", 3) > i) continue;
                g = Trig{v.port, v.kind, v.i, a - v.t}; break;
            }
            T[k].push_back(g);
        }
    }
    for (int k = 0; k < 2; k++) { size_t n = P[k].rows.size(), m = P[k].reqs.size(); s[k].ready.assign(n, -1); s[k].end.assign(n, -1); s[k].acc.assign(m, -1); s[k].last.assign(m, -1); s[k].adone.assign(m, -1); }
    // the picture's flush (15 MB) and the frame state (2.6 MB) go by, spread over the rows
    u64 wr_acc = ki("wr", 233472 + 16950), rd_acc = ki("rd", 24288); double done_rows = 0; u64 wd = 0, rdn = 0; u64 waddr = 0x1f0000000ull, raddr = 0x1e0000000ull;
    i64 t = 0, t0 = min(P[0].reqs[0].acc, P[1].reqs.empty() ? (i64)1e18 : P[1].reqs[0].acc); size_t fin = 0; i64 last_end = 0, last_rec = 0;
    for (auto& p : P) for (auto& r : p.rows) last_rec = max(last_rec, r.end);
    u64 beats = 0;
    for (t = t0; fin < total; t++) {
        for (int k = 0; k < 2; k++) {
            S& x = s[k]; Port& p = P[k];
            // ---- writer: finish, then take
            if (x.w_on && t >= x.w_end) { x.end[x.w_row] = x.w_end; int r = p.rows[x.w_row].req; if ((int)x.w_row == p.reqs[r].r1 - 1) x.last[r] = x.w_end; x.w_row++; x.w_on = false; fin++; last_end = max(last_end, x.w_end); }
            if (!x.w_on && x.w_row < p.rows.size() && x.ready[x.w_row] >= 0 && t >= x.ready[x.w_row]) {
                const Row& r = p.rows[x.w_row]; bool ok = true;
                if (r.stall > 0 && rel > 0 && r.req >= rel) { i64 lag = r.take - p.rows[p.reqs[r.req - rel].r1 - 1].end; if (lag > 0) ok = t >= x.last[r.req - rel] + lag; }
                if (ok) { x.w_on = true; x.w_end = t + (r.end - r.take); }
            }
            // ---- data: one beat a clock, in order
            if (!x.q.empty()) {
                Beat& b = x.q.front(); bool have = b.hit ? t >= b.at : D.done[k][b.tok] <= D.t;
                x.occ += x.q.size(); x.busy++;
                if (have) { if (b.last) x.ready[b.row] = t + 2; x.q.pop_front(); }
            }
            // ---- address side
            if (!x.in_req && x.rq < p.reqs.size() && t >= x.a_free) {
                const Trig& g = T[k][x.rq]; i64 b = g.kind == 0 ? s[g.port].last[g.i] : g.kind == 1 ? s[g.port].acc[g.i] : g.kind == 3 ? s[g.port].adone[g.i] : 0;
                if (b >= 0 && t >= b + g.lag) { x.in_req = true; x.acc[x.rq] = t; x.a_free = t + idl; }
            }
            if (x.in_req && t >= x.a_free) {
                const Row& r = p.rows[x.row];
                bool room = x.beat > 0 || x.row < x.w_row + (size_t)ring;
                if (room && D.done[k].size() >= 0) {
                    int n = kb ? 1 : r.beats;                 // without a cache a row's burst is one address
                    bool lastrow = false; int extra = 0;
                    for (int i = 0; i < n; i++) {
                        u64 a = r.addr + 64 * x.beat; beats++;
                        bool h = kb && C[k].look(a); Beat b{h, 0, t + lh, (int)x.row, x.beat == r.beats - 1};
                        if (!h) { b.tok = D.read(k, a); extra = tagp; }
                        x.q.push_back(b); x.beat++;
                    }
                    x.a_free = t + 1 + extra;
                    if (x.beat == r.beats) { x.beat = 0; x.row++; lastrow = (int)x.row == p.reqs[x.rq].r1; }
                    if (lastrow) { x.adone[x.rq] = t; x.in_req = false; x.rq++; x.a_free = t + 2; }
                }
            }
        }
        done_rows = (double)(s[0].row + s[1].row) / total;
        while (wd < wr_acc * done_rows && D.wout < D.p.wbuf * D.p.ch) { for (int i = 0; i < 16; i++) { D.add(waddr, true, -2, 0); waddr += 64; wd++; } }
        while (rdn < rd_acc * done_rows) { D.add(raddr, false, -2, 0); raddr += 64; rdn++; }
        D.tick();
        if (t > 60000000) { fprintf(stderr, "no end\n"); return 3; }
    }
    if (K.count("dump")) { FILE* o = fopen(ks("dump", "").c_str(), "w"); for (int k = 0; k < 2; k++) for (size_t i = 0; i < P[k].reqs.size(); i++) fprintf(o, "%d %zu %lld %lld\n", k, i, (long long)s[k].acc[i], (long long)s[k].last[i]); fclose(o); }
    double pred = len + (last_end - last_rec);
    double busy = 0; for (auto& c : D.ch) busy += c.busy; busy /= D.ch.size() * (t - t0) * D.tck;
    printf("%s: %sbeats %llu hits %llu; frame %.0f clocks (recorded %lld); %.1f bytes a clock, bus %.2f, in flight %.1f / %.1f\n", dir.c_str(), tag.c_str(), (unsigned long long)beats,
           (unsigned long long)(C[0].hits + C[1].hits), pred, (long long)len, (double)D.ours / (t - t0), busy, (double)s[0].occ / max<u64>(1, s[0].busy), (double)s[1].occ / max<u64>(1, s[1].busy));
}
