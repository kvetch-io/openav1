#!/usr/bin/env python3
"""chain_model.py [options] <col_probe.txt or whole-decoder log> ... (K60-257, docs/column-chain.md): the filter chain and the flush behind
reconstruction by superblock columns, with the design's own rules, against today's rows.

  reconstruction  superblock i takes the clocks between its start and the moment the next start was offered (holds left out). It is COMPLETE when
                  its last sample and its last block information are written: from the probe; at the next start without one.
  chain           reads superblock i when it is complete, the one before is read and its output has room; takes the clocks the chain took between the last reads
                  of the two superblock columns in the slowest plane (probe), or an even share of its band (log). The slot before the filters is free then.
  output          superblock i's last sample leaves LAG clocks (probe) after the next superblock's columns come in; at a row's end by itself.
  flush           strips of K superblocks, each as soon as its last superblock is out, at 8 samples a clock + LOSS clocks a line; a slot behind the filters is
                  free when the flush has read its strip. A band's strip has the band's lines shifted up by 19 (luma); the picture's last band has them all, and
                  if that is more than a slot is high it takes two slots a superblock.
  -D slots before the filters, -F after, in superblocks of 128 (four times as many of 64); -K strip in luma samples; -x read cost (clocks a frame)
  --even: spread a band's clocks evenly although the probe knows better; --ibc: a superblock starts only when the one D before it is in DRAM (WL clocks after
  its strip was read), as frames that allow block copy need.
"""
import argparse, os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
SHIFT = 19

def parse_probe(fn, frame=0):
    fr = []; cur = None
    for ln in open(fn):
        a = ln.split(); k = a[0]
        if k == "A": continue
        v = [int(x) for x in a[1:] if x.lstrip("-").isdigit()]
        if k == "F": cur = dict(mr=v[1], mc=v[2], sb=128 if v[3] else 64, upw=v[4], cdef=v[5], lr=v[6], S=[], W={}, B={}, E={}, C={}, L={}, R=[], D=[]); fr.append(cur)
        if cur is None: continue
        if k == "S": cur["S"].append(v)
        elif k == "W": cur["W"][v[0], v[1]] = v[2:]
        elif k in "BE": cur[k][v[1]] = v[0]
        elif k == "C": cur["C"].setdefault((v[0], v[2]), {})[v[1]] = v[3:]
        elif k == "L": cur["L"][v[0], v[1]] = v[2]
        elif k in "RD": cur[k].append(v[0])
        elif k == "X": cur["end"] = v[0]
    out = []
    for f in fr:
        if "end" not in f or not f["E"]: continue
        u = f["sb"] // 4; nc = -(-f["mc"] // u); nr = -(-f["mr"] // u); n = nc * nr; S = f["S"]
        assert len(S) == n, (fn, len(S), n)
        assert all((S[i][2] // u, S[i][3] // u) == divmod(i, nc) for i in range(n)), "superblocks out of raster order"
        s = [(S[i + 1][0] if i + 1 < n else max(f["W"][nr - 1, nc - 1][1:])) - S[i][1] for i in range(n)]
        comp = []                                           # clocks from the next start (taken) to the last write
        for i in range(n):
            last = max(f["W"][divmod(i, nc)][1:]); comp.append(last - (S[i + 1][1] if i + 1 < n else last))
        b, lag, tail = [], [], []
        for r in range(nr):
            t = f["B"][r]; q = []
            for c in range(nc):
                e = max(v[1] for v in f["C"][r, c].values() if v[1] >= 0); q.append(e - t); t = e
            b += q; tail.append(f["E"][r] - t)
            for c in range(nc):
                o = max(v[2] for v in f["C"][r, c].values()); e = max(v[1] for v in f["C"][r, c].values()); lag.append(max(0, o - e))
        fl = [f["D"][r] - max(f["R"][r], f["D"][r - 1] if r else 0) for r in range(nr)] if len(f["D"]) >= nr else None
        out.append(dict(nc=nc, nr=nr, sb=f["sb"], h=4 * f["mr"], w=4 * f["mc"], s=s, comp=comp, b=b, lag=lag, tail=tail, fl=fl, band=[f["E"][r] - f["B"][r] for r in range(nr)],
                        t0=S[0][0], end=f["end"], probe=f))
    return out

def parse_log(fn):
    import store_model as sm
    f = sm.parse(fn)
    if not f or "bad" in f: return []
    nc, nr = f["nc"], f["nr"]; w = next((c for c in (3840, 1920) if -(-c // f["sb"]) == nc), nc * f["sb"]); h = {3840: 2160, 1920: 1080}.get(w, nr * f["sb"])
    f.update(w=w, h=h, comp=[0] * (nc * nr), band=f["b"], b=[f["b"][r] / nc for r in range(nr) for _ in range(nc)], lag=[f["b"][r] / nc * 48 / f["sb"] for r in range(nr) for _ in range(nc)], tail=[0] * nr)
    return [f]

def flush_clk(f, w, lines, loss): return 1.5 * w * lines / 8 + 2 * lines * loss

def today(f, loss=7.05, w2=3, tail=False):
    nc, nr = f["nc"], f["nr"]; rows = 2 if f["sb"] == 128 else 4; t = f["t0"]; ce = [0] * nr; fd = [0] * nr; cp = fp = 0
    for r in range(nr):
        if r >= rows: t = max(t, ce[r - rows])
        t += sum(f["s"][r * nc:(r + 1) * nc]); cp = ce[r] = max(t, cp, fd[r - w2] if r >= w2 else 0) + f["band"][r]
        for q in ([r - 1] if r else []) + ([r] if r == nr - 1 else []):
            fp = fd[q] = max(cp, fp) + flush_clk(f, f["w"], min(f["sb"], f["h"] - q * f["sb"]), loss)
    return (max(fp, cp) if tail else cp)

def columns(f, D, F, Kpx, loss, extra=0, even=False, ibc=None, tail=False, stat=None, lastK=None, carry=True, rows=None):
    nc, nr, sb = f["nc"], f["nr"], f["sb"]; n = nc * nr; m = 1 if sb == 128 else 4; D *= m; F *= m; K = max(1, Kpx // sb); add = extra / n
    b = [f["band"][r] / nc for r in range(nr) for _ in range(nc)] if even else f["b"]
    t = f["t0"]; rd = [0.0] * n; of = [0.0] * n; fr = [None] * n; dr = [None] * n; cp = fp = 0.0; nxt = 0; unit = []; open_ = [[], []]; held = wait = roomw = 0.0
    def lines(r):
        top = r * sb - (SHIFT if r and ibc is None else 0); bot = f["h"] if r == nr - 1 or ibc is not None and r == nr - 1 else (r + 1) * sb - (SHIFT if ibc is None else 0)
        return bot - top
    two = lines(nr - 1) > sb                                # the last band is higher than a slot: two slots a superblock
    for r in range(nr):
        k = max(1, (lastK or Kpx) // sb) if two and r == nr - 1 else K
        unit += [(r, a, min(a + k, nc)) for a in range(0, nc, k)]
    def leave(i):                                           # superblock i's output is complete: flush the strips it ends
        nonlocal fp, nxt
        while nxt < len(unit) and unit[nxt][0] * nc + unit[nxt][2] - 1 <= i:
            r, a, e = unit[nxt]; w = min(f["w"], e * sb) - a * sb
            fp = max(fp, of[r * nc + e - 1]) + flush_clk(f, w, lines(r), loss)
            for c in range(a, e): fr[r * nc + c] = fp; dr[r * nc + c] = fp + (ibc or 0)
            # packed samples that do not fill a beat stay for the next strip (up to 100 luma columns): that superblock's slot goes with the next strip
            if carry and e < nc: open_[0] = [r * nc + c for c in range(max(a, e - (1 if sb == 128 else 2)), e)]; [fr.__setitem__(q, None) for q in open_[0]]
            if carry and a: [fr.__setitem__(q, fp) for q in open_[1]]
            open_[1] = open_[0]
            nxt += 1
    for i in range(n):
        r, c = divmod(i, nc); t0 = t
        if rows is None: t = max(t, rd[i - D]) if i >= D else t
        elif r >= rows: t = max(t, rd[(r - rows + 1) * nc - 1])   # the store before the filters still holds whole rows (tools/column_steps.py)
        if ibc is not None and i >= D:
            assert dr[i - D] is not None, "deadlock: block copy waits for a strip that waits for this superblock"
            t = max(t, dr[i - D])
        held += t - t0
        t += f["s"][i] + add; done = t + max(0, f["comp"][i])
        st = max(cp, done); wait += st - cp
        if c and i: of[i - 1] = st + f["lag"][i - 1]; leave(i - 1)
        # room behind the filters: slots in use when superblock i's columns come out
        need = F // 2 if two and r == nr - 1 else F         # (in the last band the bands before are counted as if they were high too: pessimistic)
        j = i - need
        if j >= 0:
            assert fr[j] is not None, "deadlock: %d slots behind the filters, strips of %d" % (need, K)
            roomw += max(0, fr[j] - st); st = max(st, fr[j])
        cp = rd[i] = st + b[i]
        if c == nc - 1: cp += 0 if even else f["tail"][r]; of[i] = max(cp, of[i - 1] if c else 0); leave(i)
    if stat is not None: stat.update(held=held, wait=wait, room=roomw)
    return max(fp, cp) if tail else cp

def load(fns):
    fs = []
    for fn in fns:
        pr = open(fn, errors="replace").read(300).startswith(("F ", "A ", "S "))
        for k, f in enumerate(parse_probe(fn) if pr else parse_log(fn)):
            name = os.path.basename(os.path.dirname(fn)) if pr else os.path.basename(fn).replace("whatif-", "").replace(".log", ""); fs.append((name + (":%d" % k if pr else ""), f))
    return fs

if __name__ == "__main__":
    p = argparse.ArgumentParser(); p.add_argument("files", nargs="+"); p.add_argument("-D", type=int, default=10); p.add_argument("-F", type=int, default=11); p.add_argument("-K", type=int, default=512)
    p.add_argument("--loss", type=float, default=0.9); p.add_argument("--rowloss", type=float, default=7.05, help="clocks a line lost by the flush of whole rows: 7.05 before K60-263, 0 with it"); p.add_argument("-x", type=float, default=24400); p.add_argument("--even", action="store_true"); p.add_argument("--tail", action="store_true"); p.add_argument("--ibc", type=float); p.add_argument("--lastK", type=int); p.add_argument("--nocarry", action="store_true"); p.add_argument("-q", action="store_true")
    a = p.parse_args(); fs = load(a.files); A = B = 0; w = (-99, "")
    for n, f in fs:
        o = today(f, a.rowloss, tail=a.tail); st = {}; c = columns(f, a.D, a.F, a.K, a.loss, a.x, a.even, a.ibc, a.tail, st, a.lastK, not a.nocarry); A += o; B += c; d = 100 * (c / o - 1); w = max(w, (d, n))
        if not a.q: print(f"{n:34s} sb {f['sb']:3d} measured {f['end']:9d} today's replay {o:9.0f} columns {c:9.0f} {d:+6.2f} %  held {st['held']:8.0f} chain waits {st['wait']:9.0f} for room {st['room']:7.0f}")
    print(f"D {a.D} F {a.F} K {a.K} loss {a.loss} extra {a.x:.0f}{' even' if a.even else ''}{' against rows with loss %g' % a.rowloss if a.rowloss != 7.05 else ''}{' ibc' if a.ibc is not None else ''}{' last band ' + str(a.lastK) if a.lastK else ''}{' whole beats' if a.nocarry else ''}: {len(fs)} frames, all {100 * (B / A - 1):+.2f} %, worst {w[0]:+.2f} % ({w[1]})")
