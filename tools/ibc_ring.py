"""share of block copies whose luma source is on the chip: today's two rows, or a ring of the last D superblocks (raster order)"""
import sys,json,numpy as np
sys.path.insert(0,'tb'); from tile_model import T
p,sb=sys.argv[1],int(sys.argv[2]); W=int(sys.argv[3])
j=json.loads(open(p+'.jsonl').readline()); a=np.fromfile(p+'.bin',np.int16).reshape(-1,14)[:j['n']]
a=[x for x in a if x[3]&128]; nc=-(-W>>sb) if 0 else (W+(1<<sb)-1)>>sb; keep=2 if sb==7 else 4
res={}; dist=[]
for x in a:
    r,c,bs=int(x[0]),int(x[1]),int(x[2]); mvy,mvx=int(x[6])>>3,int(x[7])>>3
    w,h=4*int(T.Num_4x4_Blocks_Wide[bs]),4*int(T.Num_4x4_Blocks_High[bs]); y=r*4+mvy; xx=c*4+mvx
    cur=(r*4>>sb)*nc+(c*4>>sb); old=(y>>sb)*nc+(xx>>sb)         # the oldest superblock of the source: its top left
    dist.append((cur-old,w*h,((r*4>>sb)-(y>>sb))>=keep,(r*4>>sb)==(y>>sb)))
n=len(dist); A=sum(d[1] for d in dist)
print(p.split('/')[-1],"copies",n,"superblocks a row",nc,"| oldest rows gone from today's store: %.1f %%"%(100*sum(d[2] for d in dist)/n),"| source in the same superblock row: %.1f %%"%(100*sum(d[3] for d in dist)/n))
for D in (4,6,8,10,12,16,32): print("ring of %d: whole source on the chip %.1f %% of copies, %.1f %% of samples"%(D,100*sum(d[0]<D for d in dist)/n,100*sum(d[1] for d in dist if d[0]<D)/A))
