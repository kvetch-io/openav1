"""mkblk.py <census prefix> <gm.json> <out dir> frame...: block lists for warpmodel from mc_census.py's records and gm.py's parameters"""
import sys, json, os
import numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../tb"))
import tile_model as tm
W4 = np.array(tm.T.Num_4x4_Blocks_Wide) * 4; H4 = np.array(tm.T.Num_4x4_Blocks_High) * 4
pre, gmf, out = sys.argv[1:4]
a = np.fromfile(pre + ".bin", dtype=np.int16).reshape(-1, 14); fr = {}
for l in open(pre + ".jsonl"): j = json.loads(l); fr[j["frame"]] = j
gm = json.load(open(gmf))
for fi in map(int, sys.argv[4:]):
    f = fr[fi]; g = gm[str(fi)]; b = a[f["first"]:f["first"] + f["n"]]
    with open(f"{out}/blk{fi}.txt", "w") as o:
        o.write(f"{f['w']} {f['h']} {os.environ.get('P10','1')} " + " ".join(str(v) for r in g["params"] for v in r) + "\n")
        for r, c, sz, fl, r0, r1, m0r, m0c, m1r, m1c, i0, i1, no, nc in b.tolist():
            w, h = int(W4[sz]), int(H4[sz]); comp = fl & 1; gw = (fl >> 3) & 1
            w0 = int(gw and g["type"][r0] > 1 and min(w, h) >= 8); w1 = int(gw and comp and g["type"][max(r1, 0)] > 1 and min(w, h) >= 8)
            if fl & 4: w0 = 2
            w = min(w, f["w"] - c * 4) if False else w
            o.write(f"{c*4} {r*4} {w} {h} {comp} {w0} {w1} {r0} {max(r1,0)} {(fl>>6)&1} {int(w0>0)+w1} {m0r} {m0c} {m1r} {m1c}\n")
