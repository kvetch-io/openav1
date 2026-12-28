"""val.py <lat> <rate> [frames..]: warpmodel of today's design against the card's counters (u250-b31-537943f), PierSeaSide-aom-grain"""
import csv, os, re, subprocess, sys
import numpy as np
lat, rate = sys.argv[1:3]
r = list(csv.reader(open(os.path.expanduser("~/ctc/all-u250-b31-537943f/perf/recon_PierSeaSide-aom-grain.csv")))); H = r[0]
card = {int(x[0].split()[-1]): dict(zip(H[1:], map(int, x[1:]))) for x in r[1:]}
fr = [int(x) for x in sys.argv[3:]] or [f for f in range(5, 60) if os.path.exists(f"mp/blk{f}.txt")]
E = {k: [] for k in ("span", "fetch", "Ah", "Av", "Bh", "Bv", "wr", "rd", "bt")}
for f in fr:
    o = subprocess.run(["./warpmodel", f"mp/blk{f}.txt", f"lat={lat}", f"rate={rate}"], capture_output=True, text=True).stdout
    if "span" not in o: print(f, "model failed"); continue
    n = [int(x) for x in re.findall(r"-?\d+", o)]
    m = dict(span=n[0], fetch=n[1], Ah=n[4], Av=n[7], wr=n[9], Bh=n[14], Bv=n[15], rd=n[19], bt=n[20])
    c = card[f]; cb = sum(v for k, v in c.items() if k.startswith("B_"))
    k = dict(span=cb - c["B_IDLE"], fetch=c["B_MC_FETCH"], Ah=c["M_filt_h_busy"], Av=c["M_filt_v_busy"], wr=c["M_patch_writes"], Bh=c["M_lb_h_busy"], Bv=c["M_lb_v_busy"], rd=c["M_rf_reads"], bt=c["M_rf_beats"])
    for q in E: E[q].append((m[q], k[q]))
    w = c["B_MC_STRIPM"]
    if w > 60000 or f == 30: print(f"{f:3d} warp strips {w:7d} frame {cb:8d} B_IDLE {c['B_IDLE']:7d} | " + " ".join(f"{q} {m[q]}/{k[q]} {m[q]/max(1,k[q]):.3f}" for q in ("span", "fetch", "Ah", "Av", "Bh", "bt")))
for q, v in E.items():
    a = np.array(v, float); print(f"{q:6s} sum ratio {a[:,0].sum()/a[:,1].sum():.4f}  rms of the per-frame error {100*np.sqrt((((a[:,0]-a[:,1])/np.maximum(a[:,1],1))**2).mean()):.1f} %  frames {len(a)}")
