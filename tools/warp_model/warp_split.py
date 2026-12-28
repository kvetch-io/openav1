#!/usr/bin/env python3
"""warp_split.py <run dir>: clocks per 8x8 warp run, by step, from pred_probe.txt (tb/pred_probe.sv, PRED_PROBE=1).
Lane A = luma (u_rf, u_mc), lane B = chroma (u_lb). A run is a warp run when its strip is 8 x 8 and the block FSM went
through B_MC_STRIPM for it (state of recon_top with no scaled reference). Everything is counted over the clocks in which the
block FSM is issuing strips of warped units ('phase'), split by the plane being issued."""
import sys, collections
sys.path.insert(0, sys.argv[2] if len(sys.argv) > 2 else "tools")
F = [("bst",5),("rs",5),("quiet",1),("nowr",1),("ev",1),("kind",2),("slot",2),("nbv",1),("nbs",2),("cur",2),("btake",1),("ttake",1),("evpl",2),("tpl",2),("ready",4),
     ("va",1),("drained",1),("lva",1),("lhold",1),
     ("rfreq",1),("rfacc",1),("rfslot",2),("ast",3),("alloc",5),("rows",5),("wr",1),("rfdone",1),("pq",2),("hst",3),("pend",1),("vst",3),("fe",1),("hav",1),("mst",1),("msts",2),("mdone",1),("mdones",2),
     ("lreq",1),("lacc",1),("sq",3),("sacc",1),("sslot",2),("last",3),("lalloc",5),("lrows",5),("lwr",1),("lrfdone",1),("lpq",2),("lhst",3),("lpend",1),("lvst",3),("lfe",1),("lhav",1),("lst",1),("lsts",2),("ldone",1),("ldones",2),
     ("stw",7),("sth",7),("lstw",7),("lsth",7)]
W = sum(w for _, w in F); p = W; pos = {}
for n, w in F: p -= w; pos[n] = (p, (1 << w) - 1)
ns = {}; exec("def dec(v):\n return (" + ",".join(f"(v>>{pos[n][0]})&{pos[n][1]}" for n, _ in F) + ")\n", ns); dec = ns["dec"]
I = {n: i for i, (n, _) in enumerate(F)}
bstn = dict(l.split("=") for l in "0=IDLE".split())
C = {k: collections.Counter() for k in ("Y", "UV", "both", "none")}
ev = {"A": collections.defaultdict(list), "B": collections.defaultdict(list)}
STRIP, STRIPM, STRIP2, FETCH, NEXT = [int(x) for x in (sys.argv[3] if len(sys.argv) > 3 else "16,17,18,19,20").split(",")]
warpA = []; warpB = []          # accept clocks of warp strips
prev = None; warp = False; ph = None; bcnt = collections.Counter()
pn = pv = None; tot = 0; first = None
acc = {"A": [], "B": []}; prevs = None
def spans():
    global pn, pv
    for l in open(sys.argv[1] + "/pred_probe.txt"):
        try: a, b = l.split(); v = int(b, 16)
        except ValueError: continue
        if pn is not None: yield pn, int(a) - pn, pv
        pn, pv = int(a), v
for n, k, v in spans():
    s = dec(v); g = lambda x: s[I[x]]
    if first is None:
        if not g("ev"): continue
        first = n
    tot += k; b = g("bst"); bcnt[b] += k
    if b == STRIP: warp = False
    if b == STRIPM: warp = True
    if g("rfacc"): acc["A"].append((n, warp)); ph = "Y" if warp else None
    if g("lacc"): acc["B"].append((n, warp))
    for L, pre in (("A", ""), ("B", "l")):
        e = ev[L]
        q = lambda x: g(pre + x)
        if L == "B" and g("sacc"): e["sacc"].append(n)
        if q("mst" if L == "A" else "st"): e["start"].append(n)
        if q("rfdone"): e["rfdone"].append(n)
        if q("mdone" if L == "A" else "done"): e["done"].append(n)
        if prevs is not None:
            pr = lambda x: prevs[I[pre + x]]
            if q("wr") and not pr("wr"): e["wr0"].append(n)
            if pr("hst") and not q("hst"): e["hend"].append(n)
    prevs = s
    # classes, lane by lane, while its fetch or its filter holds a run
    for L, pre in (("A", ""), ("B", "l")):
        q = lambda x: g(pre + x); c = C[L] = C.get(L, collections.Counter())
        astv = g("ast") if L == "A" else g("last"); req = g("rfreq") if L == "A" else (g("sq") > 0)
        act = astv or q("alloc") or q("wr") or q("pq") or q("hst") or q("pend") or q("vst") or not q("fe")
        if not act: c["lane empty"] += k; continue
        c["lane active"] += k
        a = "adr PREP/ADDR" if astv in (1, 2) else "adr ROW ring full" if astv == 3 and q("alloc") >= 16 else "adr ROW" if astv == 3 else "adr AR" if astv == 4 else \
            ("adr idle: run queue full" if req and q("pq") == 2 else "adr idle: accept" if req else "adr idle: no request")
        c[a] += k
        c["H reads" if q("hst") == 5 and q("hav") else "H waits for a row" if q("hst") == 5 else "H other" if q("hst") else "H idle, run queued" if q("pq") else "H idle, no run"] += k
        c["V busy" if q("vst") else "V idle"] += k
        c["out fifo not empty"] += k * (not q("fe")); c["pend"] += k * q("pend"); c["writer busy"] += k * q("wr")
        c["ring occ"] += k * q("alloc")
    both = ("A" if (g("hst") or g("ast")) else "") + ("B" if (g("lhst") or g("last")) else "")
    C["both"][both or "-"] += k
print("clocks", tot, "bst", dict(sorted(bcnt.items())))
nw = {L: sum(w for _, w in acc[L]) for L in "AB"}; print("strips", {L: len(acc[L]) for L in "AB"}, "warp", nw)
for L in "AB":
    print("lane", L); T = C[L]["lane active"]
    for k, x in sorted(C[L].items()): print(f"   {k:28s} {x:9d}  {x/max(1,len(acc[L])):7.2f} a strip")
    e = ev[L]; ac = e["sacc"] if L == "B" else [n for n, _ in acc["A"]]
    m = min(len(ac), len(e["start"]), len(e["rfdone"]), len(e["done"]))
    w = [x for _, x in acc[L]]
    idx = [i for i in range(1, m) if w[i] and w[i-1] and ac[i] - ac[i-1] < 80]
    if idx:
        d = lambda x, y: sum(x[i] - y[i] for i in idx) / len(idx)
        print(f"   warp runs {len(idx)}: accept to accept {sum(ac[i]-ac[i-1] for i in idx)/len(idx):.2f}; accept -> patch complete {d(e['rfdone'], ac):.1f}; accept -> start {d(e['start'], ac):.1f}; start -> done {d(e['done'], e['start']):.1f}; accept -> done {d(e['done'], ac):.1f}")
        h = collections.Counter(ac[i]-ac[i-1] for i in idx); print("   periods", h.most_common(12))
print("which lanes' fetch address side or horizontal side is at work", dict(C["both"]))
