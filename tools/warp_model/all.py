"""all.py: every inter frame of PierSeaSide-aom-grain with the candidates: frame = the model's span + the card's B_IDLE of that frame"""
import csv, os, re, subprocess
r = list(csv.reader(open(os.path.expanduser("~/ctc/all-u250-b31-537943f/perf/recon_PierSeaSide-aom-grain.csv")))); H = r[0]
card = {int(x[0].split()[-1]): dict(zip(H[1:], map(int, x[1:]))) for x in r[1:]}
V = [("today", ""), ("ring32", "ring=32"), ("il+r32", "ring=32 interleave=1"), ("64x8+il", "fetch=65 interleave=1"), ("64x64", "fetch=64"), ("64x64+pair", "fetch=64 pair=2")]
over = {k: 0 for k, _ in V}; over["card"] = 0; tot = {k: 0 for k in over}; worst = {k: (0, 0) for k in over}; n = 0; e = []; unfit = 0
for f in range(1, 60):
    if not os.path.exists(f"mp/blk{f}.txt"): continue
    n += 1; c = card[f]; cb = sum(v for k, v in c.items() if k.startswith("B_")); row = [cb]; d = {"card": cb}
    for k, a in V:
        o = subprocess.run(["./warpmodel", f"mp/blk{f}.txt", "lat=23", "rate=1.23"] + a.split(), capture_output=True, text=True).stdout
        x = [int(v) for v in re.findall(r"-?\d+", o)]; d[k] = x[0] + c["B_IDLE"]
        if k == "64x64": unfit += int(o.split("unfit")[1])
    e.append(d["today"] / cb - 1)
    for k in d: over[k] += d[k] > 5.5e6; tot[k] += d[k]; worst[k] = max(worst[k], (d[k], f))
    if cb > 5.3e6: print(f, c["B_MC_STRIPM"], d)
print("frames", n, "over 5.5 M", over); print("mean clocks", {k: v // n for k, v in tot.items()}); print("worst", worst); print("unfit", unfit, "model today against card: rms %.1f %%" % (100 * (sum(x * x for x in e) / n) ** .5))
