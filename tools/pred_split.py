#!/usr/bin/env python3
"""What a transform block waited for while its block's prediction was not ready (K60-94).

Reads pred_probe.txt and te_probe.txt (tb/pred_probe.sv, PRED_PROBE=1) of one simulated frame:
    pred_split.py <run directory>
Every clock with a transform event at the head and its block not ready is put in one class by what the lane that still
owes the block a run was doing, and marked by whether the block's record came late (syntax) or waited (prediction).
"""
import sys, collections
F = [("bst",5),("rs",5),("quiet",1),("nowr",1),("ev",1),("kind",2),("slot",2),("nbv",1),("nbs",2),("cur",2),("btake",1),("ttake",1),("evpl",2),("tpl",2),("ready",4),
     ("va",1),("drained",1),("lva",1),("lhold",1),
     ("rfreq",1),("rfacc",1),("rfslot",2),("ast",3),("alloc",5),("rows",5),("wr",1),("rfdone",1),("pq",2),("hst",3),("pend",1),("vst",3),("fe",1),("hav",1),("mst",1),("msts",2),("mdone",1),("mdones",2),
     ("lreq",1),("lacc",1),("sq",3),("sacc",1),("sslot",2),("last",3),("lalloc",5),("lrows",5),("lwr",1),("lrfdone",1),("lpq",2),("lhst",3),("lpend",1),("lvst",3),("lfe",1),("lhav",1),("lst",1),("lsts",2),("ldone",1),("ldones",2),
     ("stw",7),("sth",7),("lstw",7),("lsth",7)]
W = sum(w for _, w in F); pos = {}; p = W
for n, w in F:
    p -= w; pos[n] = (p, (1 << w) - 1)
code = "def dec(v):\n return (" + ",".join(f"(v>>{pos[n][0]})&{pos[n][1]}" for n, _ in F) + ")\n"
ns = {}; exec(code, ns); dec = ns["dec"]; I = {n: i for i, (n, _) in enumerate(F)}
for n in I: globals()["_" + n] = I[n]

d = sys.argv[1].rstrip("/")
push = [collections.deque() for _ in range(4)]; takes = collections.deque()     # (clock, engine, clock of its push)
for l in open(d + "/te_probe.txt"):
    a = l.split()
    if len(a) < 4: continue                                 # the last line of a run still going
    if a[1] == "P": push[int(a[2])].append(int(a[0]))
    elif a[1] == "K":
        e = int(a[2]); takes.append((int(a[0]), e, push[e].popleft() if push[e] else -1))
    elif a[1] == "E": print(f"engine {a[2]} falls idle at {a[0]}, held for room {a[3]} clocks")

def lane(q, ast, rows, alloc, wr, hst, hav, pend, vst, fe, sq):
    if vst or not fe: return "V+H" if hst and vst else "V" if vst else "out fifo"
    if pend: return "between sides"
    if hst: return "H" if hav or hst != 5 else "H starved (data)"
    if q: return "start / patch"
    if ast: return "fetch address"
    if alloc or wr: return "memory"
    return "lane queue" if sq else "not issued"

A = [0]*4; B = [0]*4; order = []; late = [0]*4; info = [None]*4
cls = collections.Counter(); lt = collections.Counter(); lanes = collections.Counter(); c = collections.Counter()
free_t = 0; prev_ok = False; blocks = []; wait = [0]*4; tot = 0; first = None
def spans():
    pn = pv = None
    for l in open(d + "/pred_probe.txt"):
        try: a, b = l.split(); v = int(b, 16)
        except ValueError: continue                          # x before reset
        n = int(a)
        if pn is not None: yield pn, n - pn, pv
        pn, pv = n, v
for n, k, v in spans():
    s = dec(v)
    if first is None:
        if not s[_ev]: continue
        first = n
    last = n + k; tot += k
    ok = s[_bst] == 0 and (s[_ready] >> s[_nbs]) & 1 and not (s[_rs] and s[_slot] == s[_nbs] and 0)
    if ok and not prev_ok: free_t = n
    prev_ok = ok
    if s[_btake]:
        q = s[_nbs]
        while takes and takes[0][0] < n - 2: takes.popleft(); c["probe takes unmatched"] += 1
        t = takes.popleft() if takes and takes[0][0] <= n + 2 else None
        late[q] = 1 if t and t[2] >= free_t - 1 else 0
        if t: c["record age at take"] += n - t[2]
        c["blocks"] += 1; c["blocks late"] += late[q]; info[q] = n; wait[q] = 0; order = [x for x in order if x != q] + [q]
    if s[_rfacc]: A[s[_rfslot]] += 1; c["lane A runs"] += 1; c["lane A samples"] += s[_stw]*s[_sth]
    if s[_lacc]: B[s[_cur]] += 1; c["lane B runs"] += 1; c["lane B samples"] += s[_lstw]*s[_lsth]
    if s[_rs] == 0 or s[_ttake]: c["tx idle"] += k
    if s[_hst]: c["H busy"] += k
    if s[_vst]: c["V busy"] += k
    if s[_lhst]: c["lane B H busy"] += k
    if s[_lvst]: c["lane B V busy"] += k
    if not s[_ev]: c["queue empty"] += k
    if s[_lpend] and s[_lhold]:
        c["chroma run held"] += k
        if s[_rs] and s[_tpl] == 0 and s[_drained]: c["chroma run held by a luma transform block only"] += k
    if s[_pend] and s[_rs] and not s[_quiet] and not s[_vst]: c["lane A run held, V idle"] += k
    if s[_ev] and s[_kind] == 0 and s[_rs] == 0:
        q = s[_slot]
        if not (s[_ready] >> q) & 1:
            c["WAIT prediction"] += k; wait[q] += k
            older = [x for x in order[:order.index(q)] if A[x] or B[x]] if q in order else []
            iss = s[_bst] != 0 and s[_cur] == q
            if A[q]: ln, x = "A", lane(s[_pq], s[_ast], s[_rows], s[_alloc], s[_wr], s[_hst], s[_hav], s[_pend], s[_vst], s[_fe], 0)
            elif B[q]: ln, x = "B", lane(s[_lpq], s[_last], s[_lrows], s[_lalloc], s[_lwr], s[_lhst], s[_lhav], s[_lpend], s[_lvst], s[_lfe], s[_sq])
            else: ln, x = "-", "block FSM" if iss else "landing"
            if A[q] and B[q]: ln = "A+B"
            cls[(ln, x)] += k; lt[(x, late[q])] += k; lanes[(ln, late[q])] += k
            if older: c["  while an older block is still in a lane"] += k
            if iss: c["  while the block's runs are still being issued"] += k
        elif not s[_nowr]:
            if s[_va] or not s[_drained] or s[_lva]:
                c["WAIT ports"] += k
                if not s[_va] and s[_drained]: c["  only the chroma lane in the way, luma block" if s[_evpl] == 0 else "  only the chroma lane in the way, chroma block"] += k
    if s[_mdone]: A[s[_mdones]] -= 1
    if s[_ldone]: B[s[_ldones]] -= 1
print(f"frame: clocks {first} .. {last}, {tot} counted")
for a, b in sorted(c.items(), key=lambda x: -x[1]): print(f"  {a:55s} {b:10d} {100*b/tot:6.1f} %")
w = max(1, c["WAIT prediction"])
print("the wait for prediction, by what the owing lane did (share of the wait; L = the record came late):")
for (x, l), b in sorted(lt.items(), key=lambda y: -y[1]): print(f"  {x:20s} {'L' if l else '-'} {b:10d} {100*b/w:6.1f} %")
for (x, l), b in sorted(lanes.items(), key=lambda y: -y[1]): print(f"  lane {x:4s} {'L' if l else '-'} {b:10d} {100*b/w:6.1f} %")
