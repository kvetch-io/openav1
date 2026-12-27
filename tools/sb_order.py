"""sb_order.py: are superblocks started in raster order? Counts every step back in batch 30's nightly logs (K60-257, docs/column-chain.md)"""
import re,glob,collections
R=collections.defaultdict(lambda:[0,0,0,0,0])
for fn in glob.glob("/home/jonahss/openav1-wt-next/logs/nightly-next-a3b6b67-*"):
    k=fn.split("a3b6b67-")[1]; g="dec_host" if k.startswith("dec_host") else "pairs" if "pairs" in k else "other dec_top"
    last=None; u=R[g]; got=False
    for l in open(fn,errors="replace"):
        m=re.search(r"sb_start \((\d+),(\d+)\)(?: hdr cols (\d+)\.\.(\d+))?",l)
        if not m: continue
        got=True; rc=(int(m[1]),int(m[2])); c0=m[3]; u[1]+=1
        if last:
            if rc<=last[0]: u[2 if rc==(0,0) else 3]+=1
            elif rc[0]==last[0][0] and c0 and last[1] and c0!=last[1]: u[4]+=1
        last=(rc,c0)
    u[0]+=got
for k,v in R.items(): print(k,dict(zip(("logs","superblocks","restarts at 0,0","other backward","tile edges crossed"),v)))
