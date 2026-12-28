"""dramrun.py <dump.txt> <reads>: what each memory sustains on this frame's own reads (tb/dram_model.py of K60-272, stand-alone), both lanes, `out` reads in flight a lane, a picture-write beat for each 4 read beats"""
import sys; sys.path.insert(0, "dram"); import dram_model as D
L = [[], []]; N = int(sys.argv[2])
for i, l in enumerate(open(sys.argv[1])):
    a = l.split()
    if i >= N: break
    L[int(a[0])].append((int(a[1]), int(a[2])))
tot = sum(b for q in L for _, b in q); print("reads", [len(q) for q in L], "beats", tot, end=" ")
for spec in ("card", "lp5", "lp4x", "shared"):
    for out in (16, 32):
        d = D.Dram(spec, log=lambda x: None); q = [[], []]; ix = [0, 0]; bt = [0, 0]; got = 0; w = 0; c = 0
        while got < tot:
            for p in (0, 1):
                if ix[p] < len(L[p]) and len(q[p]) < out: a, b = L[p][ix[p]]; q[p].append((d.read("p%d" % p, a, b, 64), b)); ix[p] += 1
            if w * 4 < got and d.write_room(): d.write("w", (1 << 34) + 64 * w, 64); w += 1
            d.tick(); c += 1
            for p in (0, 1):
                if q[p] and d.ready(q[p][0][0], bt[p]):
                    bt[p] += 1; got += 1
                    if bt[p] == q[p][0][1]: d.finish("p%d" % p, q[p].pop(0)[0]); bt[p] = 0
        lat = sum(d.ports[k]["lat"] for k in ("p0", "p1") if k in d.ports) / sum(d.ports[k]["reads"] for k in ("p0", "p1") if k in d.ports) / d.tck
        print(f"| {spec}/{out}: {got/c:.3f} beats/clk, lat {lat:.0f} clk", end=" ")
print()
