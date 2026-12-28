#!/usr/bin/env python3
"""ref_reuse.py <clip> <frame,..>: packed 10-bit reference beats of a frame (as ref_fetch asks), how many a line cache a lane would save, and 64-byte tiles of 12 x 4 samples
(K60-272, docs/chip-dram.md; 10-bit clips. Every row and column of the filter margin counts, so it is 7 to 25 % above the beats the RTL reads.)"""
import sys,os,collections
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__))); import readch_census as R
KB=(4,8,16,32,64,128,256)
class LRU:
    def __init__(s,n): s.n,s.d,s.miss=n,collections.OrderedDict(),0
    def touch(s,k):
        if k in s.d: s.d.move_to_end(k); return
        s.miss+=1; s.d[k]=1
        if len(s.d)>s.n: s.d.popitem(last=False)
class F(R.Frame):
    def __init__(s,h):
        super().__init__(h); s.l=[{k:LRU(k*16) for k in KB} for _ in (0,1)]; s.t=[{k:LRU(k*16) for k in KB} for _ in (0,1)]
        s.b=[0,0]; s.tb=[0,0]; s.rd=[0,0]; s.seen=set(); s.tseen=set(); s.dup=0; s.on=False
    def request(s,lane,pl,ref,x0,y0,w,h):
        if not s.on: return
        sx,sy=(s.sx,s.sy) if pl else (0,0); lx,ly=((s.W+sx)>>sx)-1,((s.H+sy)>>sy)-1
        c=R.clip3; nw=((w+3)>>2)+2; a,b=c(0,lx,x0-3)//51,c(0,lx,x0-3+4*nw-1)//51; ta,tb=c(0,lx,x0-3)//12,c(0,lx,x0-3+4*nw-1)//12
        slot=s.h.ref_frame_idx[ref-1]; tl=set()
        for k in range(h+7):
            y=c(0,ly,y0-3+k); s.rd[lane]+=1
            for x in range(a,b+1):
                q=(slot,pl,y,x); s.b[lane]+=1; s.seen.add(q)
                for v in s.l[lane].values(): v.touch(q)
            for x in range(ta,tb+1): tl.add((slot,pl,y>>2,x))
        for q in sorted(tl):
            s.tb[lane]+=1; s.tseen.add(q)
            for v in s.t[lane].values(): v.touch(q)
want=set(map(int,sys.argv[2].split(",")))
R.Frame=F; _b=F.block
cur=[-1]
_i=F.__init__
def init(s,h): cur[0]+=1; _i(s,h); s.on=cur[0] in want
F.__init__=init
for fi,h,fr,dt in R.frames(sys.argv[1],min(want),max(want)):
    if fi not in want: continue
    t=sum(fr.b); assert t or h.FrameIsIntra
    if not t: print(fi,"intra"); continue
    print(f"frame {fi}: rows {fr.rd} beats {fr.b} = {t}; distinct beats in the frame {len(fr.seen)} ({len(fr.seen)/t:.3f})")
    print("   beats left with a line cache a lane:"," ".join(f"{k}KB {sum(x[k].miss for x in fr.l)/t:.3f}" for k in KB))
    print(f"   64-byte tiles of 12x4: {sum(fr.tb)} ({sum(fr.tb)/t:.3f}), distinct {len(fr.tseen)/t:.3f}; with a cache a lane:"," ".join(f"{k}KB {sum(x[k].miss for x in fr.t)/t:.3f}" for k in KB),flush=True)
