#!/usr/bin/env python3
"""ibc_fetch_model.py <prefix of tools/mc_census.py output> <log2 superblock size>: MODEL clocks to fetch the intra block
copies of frame 0, today and from the row store + DRAM (docs/no-fb0.md, step 3; K60-258). Run from the repository root."""
import sys,json,numpy as np
sys.path.insert(0,'tb'); from tile_model import T
from collections import Counter
p,sb=sys.argv[1],int(sys.argv[2]); L=48
j=json.loads(open(p+'.jsonl').readline()); a=np.fromfile(p+'.bin',np.int16).reshape(-1,14)[:j['n']]
a=[x for x in a if x[3]&128]; keep=2 if sb==7 else 4
def ddr_rows(rows,w): c1=3 if w>32 else 2; return c1*min(rows,16)+3*max(0,rows-16)
def split(y,rows,top): return max(0,min(rows,top-y))                        # rows above the line `top`
def runs(x,w): return (((x&3)+w+3)//4+3)//4
tot=Counter(); n=Counter()
for x in a:
    r,c,bs,fl=int(x[0]),int(x[1]),int(x[2]),int(x[3]); mvy,mvx=int(x[6]),int(x[7])
    bw,bh=4*int(T.Num_4x4_Blocks_Wide[bs]),4*int(T.Num_4x4_Blocks_High[bs])
    top5=max(0,((r*4>>sb)+1-5)<<sb); tops=max(0,((r*4>>sb)+1-keep)<<sb)
    planes=[(r*4+(mvy>>3),c*4+(mvx>>3),bh,bw,0,0,0)]
    if fl&64:
        cw,ch=max(4,bw//2),max(4,bh//2); y0=(r>>1)*4+(mvy>>4); x0=(c>>1)*4+(mvx>>4)
        planes+=[(y0,x0,ch,cw,(mvy>>3)&1,(mvx>>3)&1,1)]*2
    today=0; st=0; ser=0; drows=0; dpl=0; dclk=0; reach=False; reach_all=True
    for (y,x0,h,w,hy,hx,ss) in planes:
        for s in range(0,w,64):
          for t in range(0,h,64):
            ww=min(64,w-s); hh=min(64,h-t); yy=y+t; xx=x0+s
            # today: margins, five rows of fb0, older rows from DRAM first
            nw=(ww+3)//4+2; lo=max(0,xx-3); ng=((xx-3+4*nw-1)>>2)-(lo>>2)+1; rows=hh+7
            k=split(yy-3,rows,top5>>ss) if top5 else 0
            today+=(L+ddr_rows(k,ww) if k else 0)+(rows-k)*(4+ng+nw)
            # the row store, no margin
            rows=hh+hy; k=split(yy,rows,tops>>ss) if tops else 0
            if rows-k: st+=(rows-k)*runs(xx&3,ww+hx)+5; reach_all=False
            if k: ser+=L+ddr_rows(k,ww); drows+=k; dclk+=(3 if ww>32 else 2)*k; reach=True
    tot['today']+=today; tot['store']+=st; tot['ser']+=ser
    n['copies']+=1; n['ddr']+=reach; n['whole']+=reach_all; n['w%d'%bw]+=1
    if reach:
        f=dclk if drows<=16 else max(dclk,2*16+3*(drows-16))
        tot['three']+=L+f; tot['queue']+=max(dclk,3*drows)                    # queued: 16 rows on the way in 48 clocks
print(p.split('/')[-1],'sb',1<<sb,dict(n)); print({k:round(v/1e6,3) for k,v in tot.items()})
for k in('ser','three','queue'): print(k,round((tot['store']+tot[k])/1e6,3),'M')
