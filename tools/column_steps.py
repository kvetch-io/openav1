#!/usr/bin/env python3
"""column_steps.py [--slots 10,16] [--behind 11] [--sg 4.7/6.6] [--recon M] [--each] <col_probe.txt or whole-decoder log> ... (K60-266, docs/column-chain.md section 8)
What each step after B costs, replayed with tools/chain_model.py's rules on a frame's own reconstruction and chain times. MODEL, not a measurement.
  B      whole rows in every store, the chain follows superblock by superblock (what is built)
  hold   B, and superblock i starts only when the chain has read superblock i - N (step F's hold on today's stores)
  D      the store behind the filters small (strips, --behind slots), the row store as in B
  all    both small
Maps of self-guided units are laid over the frame: a superblock in them takes at least lines x segments x --sg clocks (luma / chroma, clocks a line of a segment).
In probes of frames that had restoration (split, mix, wf in the path) a superblock's own time is first cut to the frame's median.
--recon scales reconstruction to that many M clocks. Frames narrower than 3,000 samples are left out."""
import argparse, copy, os, statistics, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chain_model as cm

def step_b(f, hold=None):
    nc, nr, sb = f["nc"], f["nr"], f["sb"]; n = nc * nr; rows = 2 if sb == 128 else 4; hold = hold and hold * (1 if sb == 128 else 4)
    t = f["t0"]; rd = [0.0] * n; end = [0.0] * nr; fd = [0.0] * nr; cp = fp = 0.0
    for i in range(n):
        r, c = divmod(i, nc)
        if c == 0 and r >= rows: t = max(t, end[r - rows])
        if hold and i >= hold: t = max(t, rd[i - hold])
        t += f["s"][i]; st = max(cp, t + max(0, f["comp"][i]))
        if c == 0 and r >= 3: st = max(st, fd[r - 3])           # fb2's ring of three rows
        cp = rd[i] = st + f["b"][i]
        if c == nc - 1:
            cp += f["tail"][r]; end[r] = cp
            for q in ([r - 1] if r else []) + ([r] if r == nr - 1 else []): fp = fd[q] = max(cp, fp) + cm.flush_clk(f, f["w"], min(sb, f["h"] - q * sb), 0)
    return cp

def small(f, before, behind):                                   # before = None: the row store holds whole rows, as in B
    if before: return cm.columns(f, before, behind, 512, 0.9, lastK=256, extra=24400)
    g = dict(f); g["s"] = list(f["s"])                          # the same replay, its hold by superblock replaced by the hold by row
    return cm.columns(g, 10, behind, 512, 0.9, lastK=256, extra=24400, rows=2 if f["sb"] == 128 else 4)

def lay(f, on, sg, cap):
    g = copy.deepcopy(f); nc, nr, sb = f["nc"], f["nr"], f["sb"]; g["b"] = []
    for i, b in enumerate(f["b"]):
        r, c = divmod(i, nc); n = min(sb, f["h"] - sb * r) * (sb // 8); b = min(b, cap) if cap else b
        g["b"].append(max(b, n * sg[0], n * 0.5 * sg[1]) if on(r, c, nc) else b)
    g["band"] = [f["band"][r] + sum(g["b"][r * nc:(r + 1) * nc]) - sum(f["b"][r * nc:(r + 1) * nc]) for r in range(nr)]
    return g

MAPS = {"none": lambda r, c, n: False, "left half": lambda r, c, n: c < n // 2, "right half": lambda r, c, n: c >= n // 2, "all": lambda r, c, n: True,
        "left third": lambda r, c, n: c < n // 3, "halves in turn": lambda r, c, n: (c < n // 2) == (r % 2 == 0)}

if __name__ == "__main__":
    p = argparse.ArgumentParser(); p.add_argument("files", nargs="+"); p.add_argument("--slots", default="10,12,16,20"); p.add_argument("--behind", type=int, default=11)
    p.add_argument("--sg", default="4.7/6.6"); p.add_argument("--recon", type=float, default=0); p.add_argument("--each", action="store_true"); a = p.parse_args()
    sg = [float(x) for x in a.sg.split("/")]; res = []; slots = [int(x) for x in a.slots.split(",")]
    for fn in a.files:
        for name, f in cm.load([fn]):
            if f["w"] < 3000: continue
            if a.recon: k = a.recon * 1e6 / sum(f["s"]); f["s"] = [x * k for x in f["s"]]
            tag = next((t for t in fn.split("/") if t[:5] in ("split", "mix50") or t[:4] == "wf36"), None); cap = statistics.median(f["b"]) if tag else None
            for m, on in MAPS.items():
                g = lay(f, on, sg, cap); b = step_b(g); v = {"D": small(g, None, a.behind)}
                for n in slots: v["hold", n] = step_b(g, n); v["all", n] = small(g, n, a.behind)
                res.append((tag or name, m, b, v))
                if a.each: print(f"{tag or name:20s} sb {f['sb']:3d} {m:15s} B {b / 1e6:6.3f} " + " ".join(f"{k if isinstance(k, str) else k[0] + str(k[1])} {100 * (x / b - 1):+.1f}" for k, x in v.items()))
    for sel, rs in (("no restoration", [r for r in res if r[1] == "none"]), ("all maps", res)):
        print(f"{sel}: {len(rs)} replays, percent of step B's clocks, mean / worst")
        for k in rs[0][3]:
            e = [(r[3][k] / r[2] - 1, r) for r in rs]; w = max(e, key=lambda x: x[0]); over = [x for x in e if x[1][2] <= 5.5e6 < x[1][3][k]]
            print(f"  {k if isinstance(k, str) else '%s %d' % k:8s} {100 * sum(x[0] for x in e) / len(e):+.2f} / {100 * w[0]:+.1f} ({w[1][0]}, {w[1][1]}: {w[1][2] / 1e6:.2f} -> {w[1][3][k] / 1e6:.2f} M); over 5.5 M by it: {len(over)}")
