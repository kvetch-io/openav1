#!/usr/bin/env python3
"""lr_uneven.py <lr_census output> <col_probe.txt> ... (K60-257, docs/column-chain.md section 5): what real maps of restoration units do to the
schedule by columns. The maps of a 4K 4:2:0 frame (tools/lr_census.py) are laid over the reconstruction and chain times measured in another 4K
frame with superblocks of 128 (probe files of tb/col_probe.sv): the times are BORROWED, only the unit maps are the frame's own.
A line of one segment takes SG clocks in a self-guided unit, 8 samples in luma, 4 in chroma. --sg takes LUMA/CHROMA pairs (one figure: the same for
both), the average over all lines of a plane, so with the extra lines at the stripes and bands in it. Today's: 27.47/30.90, measured on lr_stream alone with
superblocks of 128 (tb/test_lr_rate.py, docs/sgr-rate.md). A chroma superblock has half the lines. The strips' read cost (24,400 clocks a frame, section 5) is charged. The planes run side by side: a superblock is read when its slowest plane has read it. --luma: chroma left out.
--own <map name>=<probe file> (may be given again): that frame on its OWN reconstruction and chain times. "own" is the frame as it ran; for another speed of the
filter a superblock in or beside a self-guided unit (its reads end a little late) first gets the middle chain time of the frame's other superblocks, then the filter's cost where that is more.
--engine <map name>=<clocks>: the busiest tile engine's end in that frame. The replay takes waits for the engine as reconstruction's time and would overlap them; no order can: by
rows a frame ends no earlier than the engine's end and the last band's chain, by columns than the engine's end and the last superblock's. Marked * where this decides."""
import argparse, copy, re
import chain_model as cm
p = argparse.ArgumentParser(); p.add_argument("census"); p.add_argument("probe", nargs="*"); p.add_argument("--own", action="append", default=[]); p.add_argument("--engine", action="append", default=[]); p.add_argument("--sg", default="27.47/30.90,8,4"); p.add_argument("--luma", action="store_true"); a = p.parse_args()
maps = []; name = fr = None
for ln in open(a.census):
    if ln.startswith("== "): w = ln.split(); name = w[1] + ("_" + w[2] if w[2:3] and w[2][0] == "q" else "")
    m = re.match(r"frame (\d+)", ln)
    if m: fr = m.group(1); maps.append((name + ":" + fr, [None] * 3))
    m = re.match(r"\s+plane (\d): \S+ units, W \d+ S \d+ none \d+: (.*)", ln)
    if m and maps: maps[-1][1][int(m.group(1))] = m.group(2).split()
probes = [f for fn in a.probe for f in cm.parse_probe(fn) if f["sb"] == 128]
print("self-guided units Y/U/V, clocks a segment line | rows M | columns M | change, over %d frames' borrowed times" % len(probes))
own = dict(x.split("=", 1) for x in a.own); own = {k: cm.load([v])[0][1] for k, v in own.items()}
eng = {k: int(v) for k, v in (x.split("=", 1) for x in a.engine)}
def least(n, g, o, q):
    e = eng.get(n, 0); lo, lq = (e + g["band"][-1], e + g["b"][-1] + g["tail"][-1]) if e else (0, 0)
    return max(o, lo), max(q, lq), "*" if lo > o or lq > q else ""
selfg = lambda m, q, r, c: bool(m) and m[min(r * (128 >> (q > 0)) // 256, len(m) - 1)][min(c * (128 >> (q > 0)) // 256, len(m[0]) - 1)] == "S"
for n, mp in maps:
    ns = [sum(r.count("S") for r in m) if m else 0 for m in mp]
    if not sum(ns): continue
    if own and n not in own: continue
    mine = [own[n]] if n in own else probes
    if n in own:
        f = own[n]; nc, nr = f["nc"], f["nr"]; o = cm.today(f, 0); q = cm.columns(f, 10, 11, 512, 0.9, lastK=256, extra=24400); o, q, fl = least(n, f, o, q)
        print(f"{n:20s} {ns[0]:3d}/{ns[1]:2d}/{ns[2]:2d}   own, as run | {o / 1e6:5.2f} (measured {f['end'] / 1e6:5.2f}) | {q / 1e6:5.2f} | {100 * (q / o - 1):+.1f} %{fl}")
        S = [any(selfg(mp[q], q, i // nc, c) for q in range(3) for c in range(max(0, i % nc - 1), min(nc, i % nc + 2))) for i in range(nc * nr)]; mid = sorted(b for b, x in zip(f["b"], S) if not x)[(nc * nr - sum(S)) // 2]
        g = copy.deepcopy(f); g["b"] = [min(b, mid) if x else b for b, x in zip(f["b"], S)]
        for r in range(nr): g["band"][r] += sum(g["b"][r * nc:(r + 1) * nc]) - sum(f["b"][r * nc:(r + 1) * nc])
        mine = [g]
    for sg in ([float(y) for y in (x.split("/") * 2)[:2]] for x in a.sg.split(",")):
        O, Q, C = [], [], []; fl = ""
        for f in mine:
            g = copy.deepcopy(f); nc, nr = f["nc"], f["nr"]; nb = []
            for r in range(nr):
                lines = min(128, f["h"] - 128 * r); cum = [0.0] * 3; t = 0.0
                for c in range(nc):
                    for q in range(1 if a.luma else 3):
                        d = 128 if q == 0 else 64; m = mp[q]; base = f["b"][r * nc + c]
                        s = m and m[min(r * d // 256, len(m) - 1)][min(c * d // 256, len(m[0]) - 1)] == "S"
                        cum[q] = cum[q] + (max(base, lines * (sg[0] if q == 0 else 0.5 * sg[1]) * 16) if s else base)
                    nb.append(max(cum) - t); t = max(cum)
            g["band"] = [f["band"][r] + sum(nb[r * nc:(r + 1) * nc]) - sum(f["b"][r * nc:(r + 1) * nc]) for r in range(nr)]; g["b"] = nb
            o = cm.today(g, 0); q = cm.columns(g, 10, 11, 512, 0.9, lastK=256, extra=24400); o, q, x = least(n, g, o, q); fl = fl or x; O.append(o / 1e6); Q.append(q / 1e6); C.append(100 * (q / o - 1))
        print(f"{n:20s} {ns[0]:3d}/{ns[1]:2d}/{ns[2]:2d} {sg[0]:5.2f}/{sg[1]:5.2f} | {min(O):5.2f} to {max(O):5.2f} | {min(Q):5.2f} to {max(Q):5.2f} | {min(C):+.1f} to {max(C):+.1f} %{fl}")
