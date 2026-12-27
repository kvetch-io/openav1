#!/usr/bin/env python3
"""key_frames.py: where the clocks of the reconstruction stage go in one frame, block by block, and what faster edge
loading, prediction and adding would save (K60-274, docs/key-frames.md).

  key_frames.py check   <prefix> <frame> --card <recon csv>      the rules and the serial timeline against the card's counters
  key_frames.py census  <prefix> <frame>                         modes, sizes, planes, who wrote the neighbours, clocks by rule
  key_frames.py price   <prefix>:<frames>... --card-dir DIR --out F.json
                                                                 every candidate on every frame (frames: 0 or 0,8 or 0-3)
  key_frames.py table   F.json [<clip>:<frame> ...]              the candidates' clocks on these frames
  key_frames.py over    F.json --card-dir DIR [--limit 5.5e6]    how many of the card's frames stay over the limit

A frame's work after a candidate = the card's work less what the timeline saves on the frame's intra blocks (an inter block's
clocks hang on motion compensation, which the timeline does not have).
<prefix>: tools/tx_census.py blocks <clip> <prefix> (with x, y, bf, har, hbl, nnz). The block rules are recon_whatif.py's; the
order of events is key_frames.c, compiled on first use."""
import argparse, ctypes, json, os, subprocess, sys, tempfile
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).resolve().parent))
import recon_whatif as rw

HERE = Path(__file__).resolve().parent
BASE = rw.load_candidate(HERE / "recon_candidates/ip/built_edge.json")["rules"]
BASE.update(rw.load_candidate(HERE / "recon_candidates/ip/built_ip4_fi.json")["rules"])
BASE.update(rw.load_candidate(HERE / "recon_candidates/itx/f2_rtl_itx2d_short.json")["rules"])
WORK = ["R_SETUP", "R_PAL", "R_PAL_LAST", "R_EDGE", "R_IP_W", "R_CFL_L", "R_CFL_W", "R_RESID", "R_ADD", "R_ADD_LAST", "R_ADD_LAST2",
        "R_ADD_LAST3", "R_ADD_LAST4", "R_MIW"]
NAMES = ["pl", "x", "y", "w", "h", "pred", "pal", "inter", "coded", "nnz", "bf", "na", "nl", "setup", "pix", "cfll", "cflw", "itx", "hl", "ha", "dconly"]
PARM = ["ahead", "lg", "lsrc", "lpar", "tail", "fly", "fwd", "ipov", "split", "small", "corner", "addread", "ag", "rp"]
DEF = dict(ahead=0, lg=1, lsrc=0, lpar=0, tail=3, fly=0, fwd=0, ipov=0, split=0, small=64, corner=1, addread=1, ag=4, rp=0)


class Blocks(ctypes.Structure):
    _fields_ = [("n", ctypes.c_int64)] + [(k, ctypes.c_void_p) for k in NAMES]


def lib():
    src = HERE / "key_frames.c"
    so = Path(tempfile.gettempdir()) / f"key_frames-{os.getuid()}-{int(src.stat().st_mtime)}.so"
    if not so.exists():
        subprocess.run(["cc", "-O2", "-shared", "-fPIC", "-Wall", "-o", str(so), str(src)], check=True)
    so = ctypes.CDLL(str(so)); so.run.restype = ctypes.c_int64
    return so


def load(prefix, frame):
    frames, blk = rw.load_census(prefix)
    f = next(x for x in frames if x["frame"] == frame)
    sl = slice(f["off"], f["off"] + f["n"])
    return f, {k: v[sl] for k, v in blk.items()}


def arrays(f, b, rules, ef=None, px=None):
    """the per-block numbers of key_frames.c. ef: samples a clock of the edge filter and the upsampler (None: as built);
    px: {class: pixels a clock} over the built predictor; "v_luma": 1 = a V block takes the subsampled luma its U block loaded;
    "cfl_el": CfL's pixels a clock out"""
    px = dict(px or {}); v_luma = px.pop("v_luma", 0); el = px.pop("cfl_el", None)
    rules = dict(rules, **({"cfl_el": el} if el else {}))
    w = rw.TX_W[b["txsz"]]; h = rw.TX_H[b["txsz"]]; n = len(w)
    intra = b["kind"] == 0; pal = intra & (b["pal"] == 1); pred = intra & ~pal; cfl = pred & (b["cfl"] == 1); res = b["resid"] == 1
    fi = b["fi"] == 1; mode = b["mode"]; pang = b["pang"]
    ones = np.ones(n, dtype=np.int64)
    dirm = (mode >= 1) & (mode <= 8) & ~fi
    a = dict(pl=b["plane"], x=b["x"], y=b["y"], w=w, h=h, pred=pred, pal=pal, inter=b["kind"] != 0, coded=res, nnz=b["nnz"], bf=b["bf"], hl=b["hl"], ha=b["ha"])
    a["na"] = w + np.where(dirm & (pang < 90), h, 0); a["nl"] = h + np.where(dirm & (pang > 180), w, 0)
    args = (w, h, mode, fi, b["ha"] == 1, b["hl"] == 1, pang, b["ft"], b["apx"], b["lpx"], np.full(n, bool(f["efe"])))
    ipw = rw.ip_w_clocks(*args, rules, dc_only=cfl)
    allpix = rw.ip_w_clocks(*args, rules, dc_only=ones == 1)                      # fixed + setup
    setup = allpix - rules["ip_fixed"]
    pix = ipw - allpix
    if ef:                                                                         # directional blocks with an edge pass
        s1 = np.maximum(0, setup - 4)
        setup = np.where(dirm & (setup > 0), (4 if ef > 0 else 0) + np.ceil(s1 / abs(ef)), setup) if ef > 0 else np.where(dirm, 0, setup)
    for k, v in px.items():
        m = {"smooth": (mode >= 9) & (mode <= 11), "paeth": mode == 12, "dir": dirm & (pang != 90) & (pang != 180), "v": dirm & (pang == 90)}[k] & ~fi
        pix = np.where(m & ~cfl, np.minimum(pix, -(-w // v) * h), pix)
    c = rw.cfl_clocks(w, h, np.full(n, f["ssx"]), np.full(n, f["ssy"]), rules)
    if v_luma:                                             # 1: the timeline knows a CfL block by a load that is not 0
        c["R_CFL_L"] = np.where(b["plane"] == 2, 1, c["R_CFL_L"])
    a.update(setup=setup, pix=np.where(pred, pix, 0), cfll=np.where(cfl, c["R_CFL_L"], 0), cflw=np.where(cfl, c["R_CFL_W"], 0),
             itx=rw.itx_block(b, rules), dconly=cfl)
    return {k: np.ascontiguousarray(np.asarray(v).astype(np.int32)) for k, v in a.items()}


def struct(a):
    s = Blocks(); s.n = len(a["w"])
    for k in NAMES:
        setattr(s, k, a[k].ctypes.data)
    return s


def run(so, a, **opt):
    p = dict(DEF, **opt); o = (ctypes.c_int64 * 16)()
    so.run(ctypes.byref(struct(a)), (ctypes.c_int32 * len(PARM))(*[int(p[k]) for k in PARM]), o)
    return list(o)


def card_row(path, frame):
    r = rw.read_card(path)[frame]
    return r, sum(r[s] for s in WORK)


def cmd_check(a):
    f, b = load(a.prefix, a.frame); so = lib()
    ar = arrays(f, b, BASE); o = run(so, ar)
    r, work = card_row(a.card, a.frame)
    m = {"R_SETUP": o[0], "R_EDGE": o[1], "R_IP_W": o[2], "R_CFL_L": o[3], "R_CFL_W": o[4], "R_RESID": o[5], "R_ADD": o[6]}
    print(f"{rw.clip_name(a.prefix)} frame {a.frame}: {f['n']} transform blocks, inter-intra {f['ii']}")
    for k, v in m.items():
        print(f"  {k:10s} model {v:>10,}  card {r[k]:>10,}  {v - r[k]:+,}")
    k = sum(r[f"R_ADD_LAST{x}"] for x in ("", "2", "3")); print(f"  {'ADD_LAST..3':10s} model {o[7]:>9,}  card {k:>10,}  {o[7] - k:+,}")
    print(f"  residual path, one block after the other: {int((ar['coded'] * (ar['nnz'] + 4 + ar['itx'])).sum()):,} clocks")
    k = r["R_ADD_LAST4"] + r["R_MIW"]; print(f"  {'bookkeep':10s} model {o[9]:>10,}  card {k:>10,}")
    print(f"  {'work':10s} model {o[10]:>10,}  card {work:>10,}  {100 * (o[10] - work) / work:+.2f} %;  card idle {r['R_IDLE']:,}, engines {r['P_engines']:,}")


CLASS = ["dc", "v", "h", "dir <90", "dir 90-180", "dir >180", "smooth", "paeth", "filter", "cfl"]


def classes(b):
    m, g, fi = b["mode"], b["pang"], b["fi"] == 1
    c = np.full(len(m), -1)
    d = (m >= 1) & (m <= 8)
    for i, s in enumerate([m == 0, d & (g == 90), d & (g == 180), d & (g < 90), d & (g > 90) & (g < 180), d & (g > 180), (m >= 9) & (m <= 11), m == 12]):
        c[s] = i
    c[fi] = 8; c[b["cfl"] == 1] = 9; c[(b["kind"] != 0) | (b["pal"] == 1)] = -1
    return c


def cmd_census(a):
    f, b = load(a.prefix, a.frame); so = lib(); ar = arrays(f, b, BASE)
    n = f["n"]; pred = ar["pred"] == 1; c = classes(b); P = pred.sum()
    edge = np.where(pred, ar["na"] // 4 + ar["nl"] + 4, 0); fixed = 5 * pred; setup = np.where(pred, ar["setup"], 0); pix = ar["pix"]
    add = np.where(ar["coded"] == 1, ar["h"] * np.maximum(1, ar["w"] // 16) + 3, 0); cf = ar["cfll"] + ar["cflw"]
    print(f"\n### {rw.clip_name(a.prefix)} frame {a.frame}: {n:,} transform blocks, {P:,} predicted, {int(ar['coded'].sum()):,} coded, blocks {int(ar['bf'].sum()):,}\n")
    print("| mode | blocks % | samples % | edge: above / left / rest | predictor: fixed 5 / edge filter / pixels | CfL | add | all, clocks | % |")
    print("|---|---:|---:|---|---|---:|---:|---:|---:|")
    smp = ar["w"] * ar["h"]; tot = (edge + fixed + setup + pix + cf + add)[pred].sum()
    for i in list(range(10)) + [None]:
        m = pred & ((c == i) if i is not None else True)
        if not m.any(): continue
        s = lambda v: f"{int(v[m].sum()):,}"
        t = (edge + fixed + setup + pix + cf + add)[m].sum()
        print(f"| {CLASS[i] if i is not None else 'all'} | {100 * m.sum() / P:.1f} | {100 * smp[m].sum() / smp[pred].sum():.1f} | {s(ar['na'] // 4)} / {s(ar['nl'])} / {s(4 * pred)} | "
              f"{s(fixed)} / {s(setup)} / {s(pix)} | {s(cf)} | {s(add)} | {int(t):,} | {100 * t / tot:.1f} |")
    print("\n| size | Y blocks % | C blocks % | clocks % | clocks a block |\n|---|---:|---:|---:|---:|")
    t = edge + fixed + setup + pix + cf + add + 1
    for z in range(19):
        m = pred & (b["txsz"] == z)
        if m.sum() < 0.002 * P: continue
        print(f"| {rw.TX_W[z]}x{rw.TX_H[z]} | {100 * (m & (b['plane'] == 0)).sum() / P:.1f} | {100 * (m & (b['plane'] > 0)).sum() / P:.1f} | {100 * t[m].sum() / t[pred].sum():.1f} | {t[m].mean():.1f} |")
    l = np.zeros(n, dtype=np.int32); u = np.zeros(n, dtype=np.int32)
    so.writers(ctypes.byref(struct(ar)), l.ctypes.data_as(ctypes.c_void_p), u.ctypes.data_as(ctypes.c_void_p))
    # block number: which records belong to this block / the one before
    bid = np.cumsum(ar["bf"]); idx = np.arange(n)
    def who(v):
        j = idx - v; r = []
        none = pred & (v == 0); prev = pred & (v == 1); same = pred & (v > 1) & (bid[j] == bid); bb = pred & (v > 1) & (bid[j] == bid - 1)
        old = pred & (v > 1) & (bid[j] < bid - 1)
        return [f"{100 * m.sum() / P:.1f}" for m in (none, prev, same, bb, old)]
    print("\n| newest writer of the samples read, % of predicted blocks | none | the transform block just before | this block, earlier | the block before | older |\n|---|---:|---:|---:|---:|---:|")
    print("| left | " + " | ".join(who(l)) + " |"); print("| above | " + " | ".join(who(u)) + " |")
    e = pred & ((l == 1) | (u == 1)); print(f"\nBlocks that read a sample of the transform block just before: {100 * e.sum() / P:.1f} %; of the last two: {100 * (pred & (((l > 0) & (l < 3)) | ((u > 0) & (u < 3)))).sum() / P:.1f} %.")
    o = run(so, ar, lg=4, lsrc=1); print(f"Tagged store, reads of 4: {100 * o[12] / max(1, o[11]):.1f} % of the left reads hit.")


# candidates: name, options of the timeline, edge filter samples a clock, pixels a clock by class
B4 = dict(lg=4, lsrc=2)
AH = dict(ahead=1, small=16)


def cands():
    s8 = dict(smooth=8, paeth=8); all8 = dict(smooth=8, paeth=8, dir=8, v=16)
    j = lambda *d: {k: v for x in d for k, v in x.items()}
    S, E, O, R = dict(tail=1), dict(fly=1), dict(ipov=2), dict(rp=3)
    return [("today", {}, None, None),
            # alone
            ("a: left store, reads of 4", dict(lg=4, lsrc=1), None, None), ("a: reads of 8", dict(lg=8, lsrc=1), None, None),
            ("a: reads of 16", dict(lg=16, lsrc=1), None, None), ("a: reads of 4 beside the above row", dict(lg=4, lsrc=1, lpar=1), None, None),
            ("b: column of 4 from the row store", B4, None, None),
            ("s: start 2 clocks sooner", S, None, None),
            ("d: edge filter 4 a clock", {}, 4, None), ("d: Paeth 8", {}, None, dict(paeth=8)), ("d: smooth 8", {}, None, dict(smooth=8)),
            ("d: directional 8", {}, None, dict(dir=8)), ("d: 8 lanes for all", {}, None, all8),
            ("e: residual added on the way out", E, None, None),
            ("c: load ahead, any size", dict(ahead=1), None, None), ("c: load ahead, up to 16x16", AH, None, None),
            ("k: V takes U's luma", {}, None, dict(v_luma=1)), ("k: CfL 8 a clock", {}, None, dict(cfl_el=8)),
            # together, in an order
            ("1. c16", AH, None, None),
            ("2. + e", j(AH, E), None, None),
            ("3. + s + k (V takes U's luma)", j(AH, E, S, O), None, dict(v_luma=1)),
            ("4. + r (next block dequantised, up to 16x16)", j(AH, E, S, O, R), None, dict(v_luma=1)),
            ("5. + edge filter 4", j(AH, E, S, O, R), 4, dict(v_luma=1)),
            ("6. + b", j(AH, E, S, O, R, B4), 4, dict(v_luma=1)),
            ("7. + Paeth 8", j(AH, E, S, O, R, B4), 4, dict(v_luma=1, paeth=8)),
            ("8. + smooth 8", j(AH, E, S, O, R, B4), 4, dict(v_luma=1, **s8)),
            ("9. + directional 8, V 16", j(AH, E, S, O, R, B4), 4, dict(v_luma=1, **all8)),
            # what one member is worth at the end, and variants
            ("6 without c", j(E, S, B4), 4, dict(v_luma=1)), ("6 without e", j(AH, S, O, R, B4), 4, dict(v_luma=1)),
            ("6 without r", j(AH, E, S, O, B4), 4, dict(v_luma=1)), ("6 without the filter", j(AH, E, S, O, R, B4), None, dict(v_luma=1)),
            ("6 with c for any size", j(dict(ahead=1), E, S, O, R, B4), 4, dict(v_luma=1)),
            ("6 with r for any size", j(AH, E, S, O, B4, dict(rp=1)), 4, dict(v_luma=1)),
            ("6 with the left store instead of b", j(AH, E, S, O, R, dict(lg=4, lsrc=1, lpar=1)), 4, dict(v_luma=1)),
            ("6 with forwarding", j(AH, E, S, O, R, B4, dict(fwd=1)), 4, dict(v_luma=1)),
            ("6, edge filter beside the pixels", j(AH, E, S, O, R, B4, dict(split=1)), 4, dict(v_luma=1)),
            ("6, residuals free (a bound)", j(AH, E, S, O, B4, dict(rp=2)), 4, dict(v_luma=1))]


def cmd_price(a):
    so = lib(); C = cands(); rows = []
    for item in a.item:
        prefix, fr = item.rsplit(":", 1); clip = rw.clip_name(prefix)
        lst = []
        for x in fr.split(","):
            lo, _, hi = x.partition("-"); lst += range(int(lo), int(hi or lo) + 1)
        for k in lst:
            f, b = load(prefix, k); r, work = card_row(Path(a.card_dir) / f"recon_{clip}.csv", k)
            cache = {}; keep = {}; res = []
            for name, opt, ef, px in C:
                key = (ef, json.dumps(px))
                if key not in cache: cache[key] = arrays(f, b, BASE, ef, px)
                # an inter frame: only what its intra blocks save is counted (an inter block's clocks hang on motion compensation,
                # which this timeline does not have)
                if key not in keep: keep[key] = {q: v[cache[key]["inter"] == 0].copy() for q, v in cache[key].items()}
                res.append(run(so, keep[key], **opt)[10])
            rows.append(dict(clip=clip, frame=k, card_work=work, idle=r["R_IDLE"], engines=r["P_engines"], res=res))
            print(clip, k, "card work", work, "model, intra blocks", res[0], file=sys.stderr, flush=True)
    json.dump(dict(names=[c[0] for c in C], rows=rows), open(a.out, "w"))


def cmd_table(a):
    d = json.load(open(a.json)); rows = d["rows"]
    if a.item:
        rows = [next(r for r in rows if f"{r['clip']}:{r['frame']}" == x) for x in a.item]
    print("| candidate | " + " | ".join(f"{r['clip']} {r['frame']}" for r in rows) + " |\n|---|" + "---:|" * len(rows))
    for i, n in enumerate(d["names"]):
        v = [(r["card_work"] - r["res"][0] + r["res"][i], r["card_work"]) for r in rows]
        print(f"| {n} | " + " | ".join(f"{x / 1e6:.2f} ({100 * (x / w - 1):+.1f} %)" if i else f"{w / 1e6:.2f}" for x, w in v) + " |")


def cmd_over(a):
    d = json.load(open(a.json)); res = {(r["clip"], r["frame"]): r["res"] for r in d["rows"]}
    over = []
    for f in sorted(Path(a.card_dir).glob("recon_*.csv")):
        for k, r in rw.read_card(f).items():
            w = sum(r[s] for s in WORK); clip = f.stem[len("recon_"):]
            if w + r["R_IDLE"] > a.limit:
                over.append((clip, k, w, r["R_IDLE"], r["P_engines"]))
    no = [o for o in over if (o[0], o[1]) not in res]
    print(f"{len(over)} frames over {a.limit:,.0f} clocks; {len(no)} have no census and are counted as unchanged, of them with more than "
          f"0.5 M clocks of work: {[f'{o[0]} {o[1]}' for o in no if o[2] > 5e5]}\n")
    print("| after | work alone over | over if today's idle stays (never under the busiest engine) | over at best: the larger of work and the busiest engine |\n|---|---:|---:|---:|")
    for i, n in enumerate(d["names"]):
        c = [0, 0, 0]; left = []
        for clip, k, w, idle, eng in over:
            q = res.get((clip, k)); x = w - (q[0] - q[i]) if q else w
            c[0] += x > a.limit; c[1] += (max(x + idle, eng) if w > 5e5 else w + idle) > a.limit; c[2] += (max(x, eng) if w > 5e5 else w + idle) > a.limit
            if x > a.limit: left.append(f"{clip} {k} {x / 1e6:.2f}")
        print(f"| {n} | {c[0]} | {c[1]} | {c[2]} |" + (f" <!-- {', '.join(left)} -->" if len(left) < 9 else ""))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    s = sp.add_parser("check"); s.add_argument("prefix"); s.add_argument("frame", type=int); s.add_argument("--card", required=True)
    s = sp.add_parser("census"); s.add_argument("prefix"); s.add_argument("frame", type=int)
    s = sp.add_parser("price"); s.add_argument("item", nargs="+"); s.add_argument("--card-dir", required=True); s.add_argument("--out", required=True)
    s = sp.add_parser("table"); s.add_argument("json"); s.add_argument("item", nargs="*")
    s = sp.add_parser("over"); s.add_argument("json"); s.add_argument("--card-dir", required=True); s.add_argument("--limit", type=float, default=5.5e6)
    a = ap.parse_args(); {"table": cmd_table, "over": cmd_over, "check": cmd_check, "census": cmd_census, "price": cmd_price}[a.cmd](a)


if __name__ == "__main__":
    main()
