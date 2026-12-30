#!/usr/bin/env python3
"""strip_slots.py <build dir>: the final picture's store by slots (rtl/pic_slots.sv, rtl/pic_flush.sv, docs/column-chain.md, K60-266 step D),
its rules without their RTL. A unit is 128 output columns of one band, a slot its place; N slots in a ring; in a last band higher than a slot a
unit takes two. Three questions, for pictures of any width and height the model reaches, every speed of reconstruction, filters, flush and DRAM:

  no slot is written before every sample in it has been read            (cases 2, 4, 5)
  no strip is read before every plane has written it                    (case 1)
  before the picture is out something can always go on                  (case 9)

The rules    reconstruction completes superblock i when i - Rd < H, Rd what the slowest plane has read; in a block-copy frame also only when
             every band above its row is in DRAM (stricter than the decoder: it copies from the rows it still has)
             a plane reads superblock i when it is complete, luma has read it before chroma, and the plane has LAG at most in flight
             luma's CDEF goes into unit u when its first superblock is read and slots(Fl .. u) <= N; chroma follows luma's
             a plane writes unit u from then on. It has written it whole when it has read NEED superblocks past it and CDEF is in unit u + 1, whose
             first columns restoration needs (or the band ends with u)
             the flush reads a strip of K units (KL in a last band with two slots each) when all planes have written it. Then Fl is the
             strip's end, less one unit if packed samples were left there for the next strip
What is checked is kept apart from the rules: for one slot, any, who lies in it and whether his samples have all been read.

1. sby, k-induction: unbounded in time, every interleaving, up to 3 bands and the widths below, a superblock column a unit. The
   books (BOOKS) are what holds in every state reached; with them each claim follows from the state alone.
2. All shapes up to 4096 wide (64 columns of 64, 32 of 128), 1 to 4 bands, super-resolution 1 to 2: here one run a shape is enough. Every
   counter only grows, and no rule that is met is ever lost by another counter's growth. So all orders end in the same state, and the run
   that always does all it can stands still if and only if any does. That property is itself checked: random orders end where the full run does.
Controls: each rule spoilt must be found, and with too few slots both parts must find the standstill."""
import random, re, subprocess, sys
from pathlib import Path
B = Path(sys.argv[1]).resolve(); B.mkdir(parents=True, exist_ok=True); ok = True

def check(what, got, want):
    global ok; ok &= got == want; print(f"{'ok  ' if got == want else 'FAIL'} {what}: {got}", flush=True)

SV = """module slots #(parameter int N = 11, H = 10, K = 4, KL = 2, CMAX = 6, NB = 3, NEED = 1, LAG = 2, FAULT = 0, W = 6)
  (input logic clk, input logic go_rec, go_ans, go_fl, go_cs, input logic [1:0] go_rd, go_wr);
    typedef logic [W-1:0] u_t;
    logic [6:0] c; logic [5:0] x; logic [1:0] nb; logic twos, pk, ibc;   // the picture and the slot looked at: any at the start, then kept
    always_ff @(posedge clk) begin c <= c; x <= x; nb <= nb; twos <= twos; pk <= pk; ibc <= ibc; end
    u_t n, lastb;                                            // units of the picture; the first of the last band
    always_comb begin n = u_t'(c); lastb = '0; if (nb >= 2) begin n = n + u_t'(c); lastb = u_t'(c); end if (nb >= 3) begin n = n + u_t'(c); lastb = lastb + u_t'(c); end end
    logic init = 1'b1;
    u_t rn, band_e, fl, dn, sa, ans, cs; u_t rd [2], wr [2], dw [2]; logic busy; u_t se;   // band_e: the end of the band the chain is in; cs: units luma's CDEF has gone into; dw: written whole
    u_t rmin, s_e, sa_row_e; logic [W:0] occ;
    u_t rn_s; logic e_rec, e_ans, e_fb, e_fe, e_cs; logic [1:0] e_rd, e_wr, e_wd; logic e_band;
    function automatic logic [W:0] slot_no(input u_t u); return (twos && u > lastb) ? {1'b0, u} + {1'b0, u_t'(u - lastb)} : {1'b0, u}; endfunction   // slots before unit u
    u_t row_e;                                               // the end of the band the flush is in
    logic [W:0] need_e [2];
    always_comb begin
        rmin = (rd[1] < rd[0]) ? rd[1] : rd[0];
        row_e = (sa < u_t'(c)) ? u_t'(c) : (sa < u_t'(c) + u_t'(c)) ? u_t'(c) + u_t'(c) : n; if (row_e > n) row_e = n;
        s_e = sa + ((twos && sa >= lastb) ? u_t'(KL) : u_t'(K)); if (s_e > row_e) s_e = row_e;
        rn_s = (rn < u_t'(c) || nb < 2) ? '0 : (rn < u_t'(c) + u_t'(c) || nb < 3) ? u_t'(c) : u_t'(c) + u_t'(c);
        e_rec = rn < n && rn - rmin < u_t'(H) && (!ibc || ans >= rn_s);
        occ = slot_no(cs + 1'b1) - slot_no(fl);
        e_cs = cs < band_e && rd[0] > cs && occ <= (W+1)'(N + ((FAULT == 3) ? 1 : 0));
        for (int p = 0; p < 2; p++) begin
            e_rd[p] = rd[p] < rn && rd[p] < band_e && (p == 0 || rd[0] > rd[1]) && rd[p] - dw[p] < u_t'(LAG);
            need_e[p] = {1'b0, wr[p]} + (ibc ? '0 : (W+1)'(NEED)); if (need_e[p] > {1'b0, band_e}) need_e[p] = {1'b0, band_e};
            e_wr[p] = wr[p] == dw[p] && wr[p] < cs && rd[p] > wr[p];
            e_wd[p] = wr[p] != dw[p] && {1'b0, rd[p]} >= need_e[p] && (cs > wr[p] || cs == band_e);
        end
        e_band = band_e < n && dw[0] == band_e && dw[1] == band_e;
        e_fb = !busy && sa < n && ((FAULT == 2) ? wr[0] : dw[0]) >= s_e && (FAULT == 1 || ((FAULT == 2) ? wr[1] : dw[1]) >= s_e);
        e_fe = busy; e_ans = ans != dn;
    end
    logic [W:0] occ_now; u_t row_s;                          // slots from the oldest wanted one to the last given out; the start of the flush's band
    always_comb begin
        occ_now = slot_no(cs) - slot_no(fl);
        row_s = (sa < u_t'(c) || nb < 2) ? '0 : (sa < u_t'(c) + u_t'(c) || nb < 3) ? u_t'(c) : u_t'(c) + u_t'(c);
    end
    // the slot x: its unit's samples still wanted; written whole by a plane
    logic [W:0] own; logic want; logic [1:0] whole;
    function automatic logic in_x(input u_t u); logic [W:0] a; a = slot_no(u); return a % (W+1)'(N) == (W+1)'(x) || (twos && u >= lastb && (a + 1'b1) % (W+1)'(N) == (W+1)'(x)); endfunction
    u_t ou;                                                  // the unit in x
    u_t keep; assign keep = (pk && se != row_e) ? se - 1'b1 : se;            // what the strip leaves behind: units from keep on are still wanted
    always_ff @(posedge clk) begin
        init <= 1'b0;
        if (init) begin
            assume (c >= 1 && c <= 7'(CMAX) && nb >= 1 && nb <= 2'(NB) && x < 6'(N));
            rn <= '0; band_e <= u_t'(c); fl <= '0; dn <= '0; ans <= '0; sa <= '0; cs <= '0; busy <= 1'b0; se <= '0; want <= 1'b0; whole <= '0; ou <= '0;
            for (int p = 0; p < 2; p++) begin rd[p] <= '0; wr[p] <= '0; dw[p] <= '0; end
        end else begin
            if (go_rec && e_rec) rn <= rn + 1'b1;
            if (go_cs && e_cs) cs <= cs + 1'b1;
            for (int p = 0; p < 2; p++) begin
                if (go_rd[p] && e_rd[p]) rd[p] <= rd[p] + 1'b1;
                if (go_wr[p] && e_wr[p]) begin wr[p] <= wr[p] + 1'b1; if (in_x(wr[p])) begin ou <= wr[p]; want <= 1'b1; if (ou != wr[p] || !want) whole <= '0; end end
                if (go_wr[p] && e_wd[p]) begin dw[p] <= wr[p]; if (in_x(dw[p]) && ou == dw[p]) whole[p] <= 1'b1; end
            end
            if (e_band) band_e <= band_e + u_t'(c);
            if (go_fl && e_fb) begin busy <= 1'b1; se <= s_e; end
            if (go_fl && e_fe) begin
                busy <= 1'b0; sa <= se; fl <= (FAULT == 5) ? se : keep; dn <= keep;
                if (want && ou < keep) want <= 1'b0;
            end
            if (go_ans && e_ans) ans <= dn;
            // a unit already in the slot is overwritten: all its samples have been read
            write: assert (!want || !((go_wr[0] && e_wr[0] && in_x(wr[0]) && ou != wr[0]) || (go_wr[1] && e_wr[1] && in_x(wr[1]) && ou != wr[1])));
            // a strip is read whose samples are not all there
            if (go_fl && e_fb && want && ou >= fl && ou < s_e) read: assert (&whole);
            if (busy && want && ou >= fl && ou < se) hold: assert (&whole);
            still: assert (sa == n || e_rec || |e_rd || e_cs || |e_wr || |e_wd || e_band || e_fb || e_fe || e_ans);
`ifdef BOOKS                                                 // what is true in every state reached: makes the claims inductive
            assert (c >= 1 && c <= 7'(CMAX) && nb >= 1 && nb <= 2'(NB) && x < 6'(N));
            assert (rn <= n && band_e <= n && (band_e == u_t'(c) || band_e == u_t'(c) + u_t'(c) || band_e == n));
            for (int p = 0; p < 2; p++) begin
                assert (rd[p] <= rn && rd[p] <= band_e && wr[p] <= rd[p] && dw[p] <= wr[p] && wr[p] - dw[p] <= 1 && dw[p] + u_t'(c) >= band_e);
                assert (rd[p] - dw[p] <= u_t'(LAG) && (ibc || dw[p] + u_t'(c) == band_e || dw[p] + u_t'(NEED) <= rd[p] || rd[p] == band_e));
                assert (wr[p] <= cs && (dw[p] + u_t'(c) == band_e || dw[p] < cs || cs == band_e));
                assert (sa <= dw[p] && (!busy || se <= dw[p]));
            end
            assert (rn - rmin <= u_t'(H) && rd[1] <= rd[0] && cs <= rd[0] && cs + u_t'(c) >= band_e && (occ_now <= (W+1)'(N) || cs <= fl));
            assert (!ibc || rn == '0 || ans >= ((rn - 1'b1 < u_t'(c)) ? '0 : (rn - 1'b1 < u_t'(c) + u_t'(c)) ? u_t'(c) : u_t'(c) + u_t'(c)));
            assert (fl == dn && ans <= dn && fl <= sa && sa - fl <= 1 && (sa == fl || (pk && sa != row_s)) && sa >= row_s && (sa < n || fl == n));
            assert (!busy || (se == s_e && se > sa));
            // the slot's own books: a unit of the window that lies in x is the one noted, and it is wanted
            assert (!want || (in_x(ou) && ou >= fl && (ou < wr[0] || ou < wr[1]) && whole[0] == (dw[0] > ou) && whole[1] == (dw[1] > ou)));
            for (int u = 0; u < NB * CMAX; u++) if (u_t'(u) >= fl && (u_t'(u) < wr[0] || u_t'(u) < wr[1]) && in_x(u_t'(u))) assert (want && ou == u_t'(u));
`endif
            fin: cover (sa == n && n > u_t'(N) && twos && pk && fl + 1'b1 != sa);
            full: cover (occ == (W+1)'(N + 1) && cs < band_e && wr[0] == dw[0]);
        end
    end
endmodule
"""
def sby(name, mode, engine, depth=0, defs="", **par):
    (B / f"{name}.sv").write_text(SV)
    g = " ".join(f"-G {k}={v}" for k, v in par.items())
    (B / f"{name}.sby").write_text(f"[options]\nmode {mode}\n" + (f"depth {depth}\n" if depth else "aigsmt none\n") + f"[engines]\n{engine}\n[script]\nplugin -i slang\n"
                                   f"read_slang {defs} --top slots {g} {name}.sv\nprep -top slots\n[files]\n{B / name}.sv\n")
    p = subprocess.run(["timeout", "3000", "sby", "-f", f"{name}.sby"], cwd=B, capture_output=True, text=True); (B / f"{name}.log").write_text(p.stdout + p.stderr)
    v = re.findall(r"DONE \((\w+)", p.stdout)
    if not v: return f"NO VERDICT rc={p.returncode}"
    if v[-1] != "FAIL": return v[-1]
    # a fault is found only by a counterexample, and by the assertion made for it: a solver that dies must not count
    a = re.search(r"failed assertion slots\.(\w+)", p.stdout); t = re.search(r"counterexample trace: (\S+)", p.stdout)
    return f"found by {a[1]}" if a and t and (B / t[1]).stat().st_size else "FAIL WITHOUT A TRACE"

class Shape:
    """one picture under the rules, all counters at once; step(rng): everything that can go on does, or a random part of it"""
    def __init__(s, nc, nu, nb, N, H, K, KL, twos, pk, ibc, need, lag, up, q=1, carry=1):
        s.nc, s.nu, s.nb, s.N, s.H, s.K, s.KL, s.twos, s.pk, s.ibc, s.need, s.lag, s.up, s.q, s.carry = nc, nu, nb, N, H, K, KL, twos, pk, ibc, 0 if ibc else need, lag, up, q, carry      # up / q: units of a band before rounding up
        s.n, s.un, s.lb = nc * nb, nu * nb, nu * (nb - 1); s.rn = s.fl = s.dn = s.sa = s.band = s.cs = 0; s.rd = [0] * 3; s.wr = [0] * 3; s.most = 0
    def sl(s, u): return u + max(0, u - s.lb) * s.twos
    def moves(s):
        nc, nu, b = s.nc, s.nu, s.band; m = []
        if s.rn < s.n and s.rn - min(s.rd) < s.H and (not s.ibc or s.dn >= s.rn // nc * nu): m.append(("rec",))
        if b < s.nb:
            for p in range(3):
                r, w = s.rd[p] - b * nc, s.wr[p] - b * nu                 # in the band
                # in flight: the superblocks past the last written column's; a stage takes the next one when that is less than lag
                if r < nc and s.rd[p] < s.rn and (p == 0 or s.rd[0] > s.rd[p]) and r - w * s.q * nc // s.up < s.lag: m.append(("rd", p))
                if w < nu and (r == nc or r * s.up >= (w + 1) * s.q * nc + s.need * s.up) and (s.cs > s.wr[p] + 1 or s.cs == (b + 1) * nu): m.append(("wr", p))
            u = s.cs - b * nu                                             # luma's CDEF at a unit's first column: that superblock is read
            if u < nu and s.rd[0] - b * nc > u * s.q * nc // s.up and s.sl(s.cs + 1) - s.sl(s.fl) <= s.N: m.append(("cs",))
            if all(w == (b + 1) * nu for w in s.wr): m.append(("band",))
        if s.sa < s.un and min(s.wr) >= s.end(): m.append(("fl",))
        return m
    def end(s): return min(s.sa + (s.KL if s.twos and s.sa >= s.lb else s.K), (s.sa // s.nu + 1) * s.nu)
    def do(s, m):
        k = m[0]
        if k == "rec": s.rn += 1
        elif k == "rd": s.rd[m[1]] += 1
        elif k == "wr": s.wr[m[1]] += 1
        elif k == "cs": s.cs += 1; s.most = max(s.most, s.sl(s.cs) - s.sl(s.fl))
        elif k == "band": s.band += 1
        else:
            e = s.end(); s.fl = s.dn = e - (min(s.carry, e - s.sa) if s.pk and e % s.nu else 0); s.sa = e
    def run(s, rng=None):
        while m := s.moves(): s.do(m[0] if rng is None else rng.choice(m))
        return s.sa == s.un
    def state(s): return s.rn, s.cs, s.fl, s.sa, s.band, tuple(s.rd), tuple(s.wr)

def shapes(size, strip, **over):
    q = 128 // size; kw = dict(N=11, H=10 * q * q, K=strip // 128, KL=max(1, strip // 256), need=1, lag=2); kw.update(over)     # units are 128 wide for both sizes
    for nc in range(1, 4096 // size + 1):
        for up in sorted({nc, nc + 1, (3 * nc + 1) // 2, 2 * nc - 1, 2 * nc}):          # output columns of the superblocks' size
            nu = -(-up // q)
            if up < nc or up * size > 4096 + size - 1: continue
            for nb in (1, 2, 3, 4):
                for twos in ((0, 1) if size == 128 else (0,)):
                    for pk in (0, 1):
                        for ibc in ((0, 1) if up == nc else (0,)): yield nc, nu, nb, dict(kw, twos=twos, pk=pk, ibc=ibc, up=up, q=q, lag=kw["lag"] + (up > nc) + q - 1)   # an output column ends inside a superblock: one more in flight
def one(size, strip, **over): return next((a for a in shapes(size, strip, **over) if not Shape(*a[:3], **a[3]).run()), None)      # the first that stands
def stands(size, strip, **over): return [a for a in shapes(size, strip, **over) if not Shape(*a[:3], **a[3]).run()]

if __name__ == "__main__":
    what = sys.argv[2:] or ["shapes", "sby"]
    if "shapes" in what:
        for strip in (512, 256, 128):
            for size in (128, 64):
                for lag in (2, 3):
                    q = 128 // size; bad = stands(size, strip, lag=lag); n = sum(1 for _ in shapes(size, strip))
                    check(f"superblocks of {size}, strips of {strip}, {lag} in flight: {n} shapes without a standstill", len(bad), 0)
                    if bad: print("     ", bad[:3])
                least = next(N for N in range(1, 12) if not one(size, strip, N=N)); held = next(H for H in range(1, 10 * q * q + 1) if not one(size, strip, H=H))
                print(f"      fewest that do: {least} slots behind the filters (there 11), {held} superblocks before them (there {10 * q * q})", flush=True)
        r = random.Random(1); every = [(z, a) for z in (128, 64) for a in shapes(z, 512)] + [(z, a) for z in (128, 64) for a in shapes(z, 512, N=6)]; diff = 0
        for z, a in r.sample(every, 1500):
            f = Shape(*a[:3], **a[3]); f.run(); g = Shape(*a[:3], **a[3]); g.run(r); diff += f.state() != g.state()
        check("random orders that end elsewhere than the full run, of 1500 (some shapes with too few slots)", diff, 0)
        check("control: 4 slots stand still", bool(one(128, 512, N=4)), True)
    if "sby" in what:
        small = dict(N=11, H=10, K=4, KL=2, CMAX=6)
        for t, o in (("12 of 128 wide, strips of 512", dict(CMAX=12, W=7)), ("12 of 128 wide, strips of 256, 3 in flight", dict(CMAX=12, W=7, K=2, LAG=3)), ("12 of 128 wide, strips of 128", dict(CMAX=12, W=7, K=1, KL=1)),
                     *((("32 of 128 wide", dict(CMAX=32, W=8)),) if "full" in what else ())):
            check(f"superblocks, at most {t}: the store's rules and no standstill, any time, any order (k-induction)", sby("prove" + re.sub(r"\W+", "_", t), "prove", "smtbmc bitwuzla", 2, "-D BOOKS", **dict(small, **o)), "PASS")
        tiny = dict(N=6, H=5, K=2, KL=1, CMAX=4)               # the same rules at half the size, for what has to be reached clock by clock
        check("half the size: proved too", sby("tiny", "prove", "smtbmc bitwuzla", 2, "-D BOOKS", **tiny), "PASS")
        check("half the size: a picture larger than the store goes through, and the store is full (cover)", sby("cover", "cover", "smtbmc bitwuzla", 40, **tiny), "PASS")
        for f, t, by in ((1, "a strip read when luma alone is there", "read"), (2, "a unit counted when it begins", "read"), (3, "one slot too many", "write"), (5, "a slot freed with samples left in it", "write")):
            check(f"control: {t}", sby(f"fault{f}", "bmc", "smtbmc bitwuzla", 40, **tiny, FAULT=f), f"found by {by}")
        check("control: 2 slots stand still", sby("few", "bmc", "smtbmc bitwuzla", 40, **dict(tiny, N=2)), "found by still")
    print("OK: {strip_slots: proved}" if ok else "strip_slots: FAILED"); sys.exit(0 if ok else 1)
