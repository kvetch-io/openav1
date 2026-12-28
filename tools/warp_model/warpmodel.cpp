// warpmodel: the prediction side of recon_top clock by clock (block FSM issuing strips, two lanes of fetch + filter, the memory),
// from a list of blocks; K60-275. Rules read from the RTL at 1785694 (recon_top B_*, mc_lane, ref_fetch, mc_filt HW8 = 2, RCH2 = 1).
//   warpmodel <blocks.txt> k=v ...
// blocks.txt: first line "W H p10 g0_0..g0_5 ...8 refs x 6 params"; then "x y w h comp warp0 warp1 ref0 ref1 chroma trimflags mv0r mv0c mv1r mv1c"
// Not in it: the transform side, OBMC / masks / inter-intra, the output FIFO's back pressure.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>
#include <array>
#include <algorithm>
using namespace std; typedef long long ll;
struct Blk { int x, y, w, h, comp, wp[2], ref[2], chroma, mv[2][2], cand; };
struct Strip { int lane, warp, rows, wclk, hclk, vclk, oclk, park, blk; int h_first; int h_rowstep; ll ax = 0, ay = 0, an = 16; int apl = 0, aref = 0; vector<unsigned char> beats; int n8; };
static ll P(map<string,double>&o, const char*k, double d) { return (ll)(o.count(k) ? o[k] : d); }
int main(int c, char** v) {
    map<string,double> o; for (int i = 2; i < c; i++) { string s = v[i]; size_t e = s.find('='); o[s.substr(0, e)] = atof(s.substr(e + 1).c_str()); }
    ll LAT = P(o, "lat", 32), RING = P(o, "ring", 16), IL = P(o, "interleave", 0), FM = P(o, "fetch", 8) /* 8: per 8x8; 64: a strip up to 64x64; 65: a row of 8x8 */,
       PAIR = P(o, "pair", 1), HOV = P(o, "runs", 0) /* 1: a run (start, hand-over) per 8x8 in a shared patch */, HR = P(o, "hrows", 1), SQ = P(o, "sq", 4), PQ = P(o, "pq", 2), NBQ = P(o, "nbq", 4), VB = P(o, "v", 0), OUTM = P(o, "out", 32), AHEAD = P(o, "ahead", 1);
    double RATE = o.count("rate") ? o["rate"] : 1.23;
    FILE* f = fopen(v[1], "r"); int W, H, p10; ll gm[8][6]; if (fscanf(f, "%d %d %d", &W, &H, &p10) != 3) return 1;
    for (auto& r : gm) for (auto& x : r) if (fscanf(f, "%lld", &x) != 1) return 1;
    vector<Blk> B; Blk b; while (fscanf(f, "%d %d %d %d %d %d %d %d %d %d %d %d %d %d %d", &b.x, &b.y, &b.w, &b.h, &b.comp, &b.wp[0], &b.wp[1], &b.ref[0], &b.ref[1], &b.chroma, &b.cand, &b.mv[0][0], &b.mv[0][1], &b.mv[1][0], &b.mv[1][1]) == 15) B.push_back(b);
    int SPB = p10 ? 51 : 64;
    auto beats = [&](ll x0, ll n, int last) { ll a = max(0LL, min((ll)last, x0)), z = max(0LL, min((ll)last, x0 + n - 1)); return (int)(z / SPB - a / SPB + 1); };
    // the strips of a block in the order the FSM issues them
    ll nfall = 0;
    auto strips = [&](int bi, vector<Strip>& out) {
        const Blk& k = B[bi]; vector<vector<Strip>> pl(3);
        for (int p = 0; p < (k.chroma ? 3 : 1); p++) {
            int s = p > 0, pw = k.w >> s, ph = k.h >> s, px = k.x >> s, py = k.y >> s, lx = (W >> s) - 1;
            bool uw = (k.wp[0] || (k.comp && k.wp[1])) && pw >= 8 && ph >= 8;
            auto fp = [&](int l, int cx, int cy, ll& ix, ll& iy) { if (k.wp[l] == 2) { ix = cx + (((ll)k.mv[l][1] * 2) >> s >> 4); iy = cy + (((ll)k.mv[l][0] * 2) >> s >> 4); return; }  // a local warp: its fitted matrix is not in the census, the block's vector stands in (skew left out)
                ll* g = gm[k.ref[l]]; ll X = ((ll)cx << s), Y = ((ll)cy << s);
                ix = ((g[2] * X + g[3] * Y + g[0]) >> s) >> 16; iy = ((g[4] * X + g[5] * Y + g[1]) >> s) >> 16; };
            int S = uw ? (FM == 8 ? 8 : 64) : 64, SH = uw ? (FM == 8 ? 8 : FM == 65 ? 8 : 64) : 64;
            for (int y = 0; y < ph; y += SH) for (int x = 0; x < pw; x += S) {
                int sw = min(S, pw - x), sh = min(SH, ph - y); vector<pair<array<int,4>, int>> parts; parts.push_back({{x, y, sw, sh}, 0});
                for (auto& pt : parts) for (int l = 0; l <= k.comp; l++) {
                    int xx = pt.first[0], yy = pt.first[1], ww = pt.first[2], hh = pt.first[3];
                    Strip t; t.lane = p > 0; t.blk = bi; t.park = k.comp && l == 0; t.warp = uw && k.wp[l]; t.n8 = 0;
                    if (t.warp) {
                        ll x0 = 1 << 30, x1 = -(1 << 30), y0 = x0, y1 = x1;
                        for (int q = 0; q < 4; q++) { ll ix, iy; fp(l, px + xx + ((q & 1) ? ww - 4 : 4), py + yy + ((q & 2) ? hh - 4 : 4), ix, iy); x0 = min(x0, ix - 7); x1 = max(x1, ix + 7); y0 = min(y0, iy - 7); y1 = max(y1, iy + 7); }
                        ll n = x1 - x0 + 1; if (FM == 8) n = 16; if (n > 72 || y1 - y0 + 1 > 72) nfall++;
                        t.rows = y1 - y0 + 1; t.wclk = (n + 31) / 32; t.n8 = ww * hh / 64;
                        t.beats.assign(t.rows, beats(x0, n, lx)); t.ax = x0; t.ay = y0; t.an = n; t.apl = p; t.aref = k.ref[l];
                        int PR = PAIR == 3 ? (p ? 1 : 2) : (int)PAIR;  // pair=3: only the luma filter takes two 8x8s at once
                        int per = (15 + HR - 1) / HR; int units = max(1, (ww / 8 + PR - 1) / PR) * (hh / 8);
                        t.hclk = per * units; t.vclk = 15 * units; t.oclk = 8 * units; t.h_first = 0; t.h_rowstep = 1;
                    } else {
                        int mr = k.mv[l][0], mc = k.mv[l][1]; ll ty = ((ll)mr * 2) >> s, tx = ((ll)mc * 2) >> s; bool yw = !(ty & 15), xw = !(tx & 15); int g = (ww + 3) / 4;
                        int nw = xw ? g : g + 2; t.rows = yw ? hh : hh + 7; ll X0 = px + xx + (tx >> 4) - (xw ? 0 : 3); t.wclk = (nw + 7) / 8;
                        t.beats.assign(t.rows, beats(X0, nw * 4, lx)); t.ax = X0; t.ay = py + yy + (ty >> 4) - (yw ? 0 : 3); t.an = nw * 4; t.apl = p; t.aref = k.ref[l]; t.hclk = t.rows * ((g + 3) / 4); t.vclk = t.hclk; t.oclk = p ? hh * ((g + 1) / 2) : hh * ((g + 3) / 4);
                    }
                    pl[p].push_back(t);
                }
            }
        }
        out.clear();
        if (!IL) { for (auto& q : pl) for (auto& t : q) out.push_back(t); return; }
        // interleaved: chroma strips as soon as their share of the luma strips is out
        size_t n = pl[0].size(), m = pl[1].size() + pl[2].size(), j = 0; vector<Strip> ch; size_t half = pl[1].size();
        for (size_t i = 0; i < half; i += (k.comp ? 2 : 1)) for (int q = 1; q < 3; q++) for (int l = 0; l < (k.comp ? 2 : 1) && i + l < half; l++) ch.push_back(pl[q][i + l]);
        for (size_t i = 0; i < n; i++) { out.push_back(pl[0][i]); while (j < m && j * n < (i + 1) * m && (!k.comp || (i & 1))) out.push_back(ch[j++]); }
        while (j < m) out.push_back(ch[j++]);
    };
    if (o.count("dump")) {   // the reads in the order the FSM issues them: lane, address, beats (packed 10-bit rows, one 128 MB area a reference)
        FILE* d = fopen("dump.txt", "w"); vector<Strip> S;
        for (size_t i = 0; i < B.size(); i++) { strips((int)i, S); for (auto& t : S) { int sh = t.apl > 0, lx = (W >> sh) - 1, ly = (H >> sh) - 1; ll st = 64LL * (((W >> sh) + SPB - 1) / SPB);
            for (int r = 0; r < t.rows; r++) { ll yy = min((ll)ly, max(0LL, t.ay + r)), a = max(0LL, min((ll)lx, t.ax)) / SPB; ll ad = ((ll)t.aref << 27) + ((ll)t.apl << 25) + yy * st + 64 * a; int nb = t.beats[r];
                int k = min<ll>(nb, (4096 - ad % 4096) / 64); fprintf(d, "%d %lld %d\n", t.lane, ad, k); if (nb > k) fprintf(d, "%d %lld %d\n", t.lane, ad + 64 * k, nb - k); } } }
        fclose(d); return 0; }
    // ---- state
    struct Run { Strip s; int seq, buf; ll acc; ll hs = -1; };
    struct Row { int beats, wclk, buf, seq, last; };
    struct Lane { deque<Strip> sq; deque<Run> pq; int ast = 0; Strip cur; int curseq = 0, curbuf = 0, r = 0; deque<Row> ring; int alloc = 0; deque<pair<ll,int>> inflight; int rxbeats = 0, ready = 0; int wleft = 0; Row wr;
        ll nx_row[2] = {-1, -1}; int nx_seq[2] = {-1, -1}; int acc = 0, pbuf = 0; int hst = 0, hcnt = 0, hdr = 0; Run h; bool pend = false; Run pd; int vst = 0, vcnt = 0, vdr = 0; Run vr; int alive = 0; ll runv = 0; deque<pair<ll,int>> done; ll ofree = 0;
        ll c_h = 0, c_hr = 0, c_v = 0, c_full = 0, c_wr = 0, c_adr = 0, c_wait = 0, reads = 0, nbeats = 0, runs = 0, empty = 0; } L[2];
    vector<int> owed(B.size(), 0); vector<char> issued(B.size(), 0); size_t nb = 0; vector<Strip> S; size_t si = 0; int bst = 0; ll bw = 0; Strip* cs = nullptr; int curb = -1;
    deque<pair<int,pair<ll,int>>> srv; double tok = 0; ll t = 0; ll f_fetch = 0, f_idle = 0, f_other = 0, ndone = 0; ll beats_t = 0;
    auto landed = [&](int i) { return i < 0 || (issued[i] && owed[i] == 0); };
    while (ndone < (ll)B.size() || nb < B.size()) {
        t++; if (t > 200000000) { fprintf(stderr, "stuck\n"); return 2; }
        // memory: beats served in order of acceptance at RATE, LAT after the address; one beat a clock and channel
        tok = min(2.0, tok + RATE); bool got[2] = {false, false};
        for (int g = 0; g < 2 && tok >= 1 && !srv.empty(); g++) { size_t q = 0; for (; q < srv.size(); q++) if (srv[q].second.first <= t && !got[srv[q].first]) break; if (q == srv.size() ) break; if (q > 0 && srv[0].second.first > t) break;
            int ln = srv[q].first; got[ln] = true; tok -= 1; beats_t++; if (--srv[q].second.second == 0) srv.erase(srv.begin() + q); L[ln].rxbeats++; }
        for (int i = 0; i < 2; i++) { Lane& a = L[i];
            // filter, vertical side
            while (!a.done.empty() && a.done.front().first <= t) { int bk = a.done.front().second; a.done.pop_front(); a.alive--; owed[bk]--; }
            if (a.vst == 1) { a.c_v++; if (--a.vcnt == 0) { a.vst = 2; a.vdr = 5; ll st = max(t + 5, a.ofree); ll dn = a.vr.s.park ? t + 7 : max(t + 8, st + 2); a.ofree = dn; a.done.push_back({dn, a.vr.s.blk}); } }
            else if (a.vst == 2) { a.c_v++; if (a.vdr > 0) a.vdr--; else a.vst = 0; }
            bool vtake = a.pend && (a.vst == 0 || (a.vst == 2 && a.vdr <= 4)); bool pendq = a.pend;
            if (vtake) { a.pend = false; a.vr = a.pd; a.vst = 1; a.vcnt = a.vr.s.vclk; }
            // horizontal side
            if (a.hst == 1) { a.c_h++; // reads row need_row when it is in the patch
                Strip& s = a.h.s; ll need; if (s.warp && s.rows > 15) { ll done8 = a.hcnt; ll u = s.hclk / 1; ll rowsband = s.rows - 15; ll units = s.vclk / 15; ll per = s.hclk / units; ll un = done8 / per, bands = max(1LL, (ll)units); need = (rowsband * un) / max(1LL, bands - 1) + (done8 % per) * HR; if (need >= s.rows) need = s.rows - 1; (void)u; }
                else need = (ll)a.hcnt * s.rows / s.hclk;
                bool av = a.nx_seq[a.h.buf] == a.h.seq && a.nx_row[a.h.buf] >= need; if (av) { a.c_hr++; if (++a.hcnt == s.hclk) a.hst = 2; } else a.c_wait++; }
            else if (a.hst == 2) { a.c_h++; if (!a.pend) { a.pend = true; a.pd = a.h; a.hst = 0; } }
            // run thread
            bool hready = a.hst == 0 && (!pendq || vtake) && a.alive < 4;
            if (a.runv > 0) a.runv--; else if (!a.pq.empty() && hready) { a.h = a.pq.front(); a.pq.pop_front(); a.runv = 2; a.hst = 3; a.hcnt = 0; a.alive++; a.runs++; }
            if (a.hst == 3 && a.runv == 1) a.hst = 1;   // mc_start, then the state: two clocks after the go
            // writer
            if (a.wleft > 0) { a.c_wr++; if (--a.wleft == 0) { a.nx_row[a.wr.buf] = (a.nx_seq[a.wr.buf] == a.wr.seq) ? a.nx_row[a.wr.buf] + 1 : 0; a.nx_seq[a.wr.buf] = a.wr.seq; a.alloc--; } }
            if (a.wleft == 0 && a.ready > 0) { Row& q = a.ring.front(); bool busy = (a.hst != 0 && a.h.buf == q.buf && a.h.seq != q.seq); if (!busy) { a.wr = q; a.wleft = q.wclk; a.ring.pop_front(); a.ready--; } }
            // data side
            while (!a.inflight.empty() && a.inflight.front().first <= t) { a.inflight.pop_front(); a.ready++; }
            while ((int)a.ring.size() > a.ready + (int)a.inflight.size() && a.rxbeats >= a.ring[a.ready + a.inflight.size()].beats) { a.rxbeats -= a.ring[a.ready + a.inflight.size()].beats; a.inflight.push_back({t + 1, 0}); }
            // address side: 1, 2 = PREP, ADDR; 3 = ROW / AR
            if (a.ast) a.c_adr++;
            if (a.ast == 1) a.ast = 2; else if (a.ast == 2) a.ast = 3;
            else if (a.ast == 3 || a.ast == 4) {   // 3 = A_ROW, 4 = A_AR: the row whose line buffer was taken a clock before is asked for
                bool fr = a.alloc < RING, al = false;
                if (a.ast == 4) { srv.push_back({i, {t + LAT, a.cur.beats[a.r - 1]}}); a.reads++; a.nbeats += a.cur.beats[a.r - 1]; if (a.r == a.cur.rows) a.ast = 0; else if (fr) al = true; else a.ast = 3; }
                else if (fr) { al = true; a.ast = 4; } else a.c_full++;
                if (al) { a.ring.push_back({a.cur.beats[a.r], a.cur.wclk, a.curbuf, a.curseq, a.r + 1 == a.cur.rows}); a.alloc++; a.r++; } }
            else if (a.ast == 0) { Strip* q = nullptr; if (i == 0) { if (bst == 4 && cs && cs->lane == 0) q = cs; } else if (!a.sq.empty()) q = &a.sq.front();
                if (q && (ll)a.pq.size() < PQ) { a.cur = *q; a.curseq = a.acc++; a.curbuf = a.pbuf; a.pbuf ^= 1; a.r = 0; a.ast = 1; Run r; r.s = *q; r.seq = a.curseq; r.buf = a.curbuf; r.acc = t; a.pq.push_back(r); if (i == 0) bst = 5; else a.sq.pop_front(); } }
        }
        // block FSM. 0 idle, 1 fixed part, 2 set-up clocks of a strip, 4 fetch, 5 next
        if (bst == 0) { f_idle++; if (nb < B.size() && landed((int)nb - (int)NBQ)) { curb = nb++; const Blk& k = B[curb]; strips(curb, S); owed[curb] = S.size(); si = 0; bw = 5 + 2 * (k.h / 4) * (k.w > 64 ? 2 : 1) + 3 + 7 * k.cand + 3 * (k.chroma ? 3 : 1) + 1 + P(o, "blk", 0); bst = 1; } }
        else if (bst == 1) { f_other++; if (--bw <= 0) { bst = 2; bw = S[0].warp ? 3 : 2; } }
        else if (bst == 2) { f_other++; if (--bw <= 0) { bst = 4; cs = &S[si]; } }
        else if (bst == 4) { f_fetch++; if (cs->lane == 1 && (ll)L[1].sq.size() < SQ) { L[1].sq.push_back(*cs); bst = 5; } }
        else if (bst == 5) { f_other++; if (++si < S.size()) { bw = S[si].warp ? 3 : 2; bst = 2; } else { issued[curb] = 1; bst = 0; } }
        while (ndone < (ll)B.size() && landed((int)ndone)) ndone++;
    }
    printf("span %lld fetch %lld other %lld idle %lld | A h %lld (reads %lld wait %lld) v %lld ringfull %lld wr %lld adr %lld runs %lld rd %lld bt %lld | B h %lld v %lld runs %lld rd %lld bt %lld | reads %lld beats %lld unfit %lld\n", t, f_fetch, f_other, f_idle,
        L[0].c_h, L[0].c_hr, L[0].c_wait, L[0].c_v, L[0].c_full, L[0].c_wr, L[0].c_adr, L[0].runs, L[0].reads, L[0].nbeats, L[1].c_h, L[1].c_v, L[1].runs, L[1].reads, L[1].nbeats, L[0].reads + L[1].reads, L[0].nbeats + L[1].nbeats, nfall);
}
