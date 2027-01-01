#!/usr/bin/env python3
"""chip_floor_overflow.py <run directory> <plan-*.tsv>: where the router's overflow lies and whose wires are in it (K60-236).
Reads congestion.rpt and nets.tsv of a tools/chip_floor.py trial run and the plan's outlines. Per part or channel: its share of the listed
overflow, by direction (H, V), the capacity of the cells, the bundles (driver>receivers). The report lists 20,000 places at most."""
import os, re,sys,collections
d,plan=sys.argv[1:3]; nets={}
for l in open(d+'/nets.tsv'):
    a=l.rstrip('\n').split('\t'); nets[a[0]]=(a[1],a[2])
P=[(a[0],a[1],*map(float,a[2:6])) for a in (l.rstrip('\n').split('\t') for l in list(open(plan))[1:])]
def where(x,y):
    for n,k,px,py,w,h in P:
        if px<=x<=px+w and py<=y<=py+h:
            e=min(x-px,px+w-x,y-py,py+h-y); return n+(' edge<50' if e<50 else '')
    near=sorted((max(px-x,x-px-w,0)+max(py-y,y-py-h,0),n) for n,k,px,py,w,h in P)[:2]
    return 'channel '+'/'.join(sorted(n for _,n in near))
V=[];c=None
for l in open(d+'/congestion.rpt') if os.path.exists(d+'/congestion.rpt') else []:
    if 'violation type' in l: c={'t':l.split()[2][0]};V.append(c)
    elif 'srcs' in l: c['n']=re.findall(r'net:(\S+)',l)
    elif 'overflow' in l: m=re.search(r'capacity:\s*(\d+)\s*usage:\s*(\d+)\s*overflow:\s*(\d+)',l); c['cap'],c['o']=int(m[1]),int(m[3])
    elif 'bbox' in l: b=[float(v) for v in re.findall(r'[\d.]+',l.split('on Layer')[0])]; c['b']=b
sh=lambda e:e[0]+'>'+('ts*' if e[1].count('ts')>=4 else e[1][:18])
tot=sum(v['o'] for v in V); print(len(V),'places, overflow listed',tot)
W=collections.Counter();N=collections.defaultdict(collections.Counter);C=collections.defaultdict(collections.Counter);D=collections.defaultdict(collections.Counter)
A=collections.Counter()
for v in V:
    b=v['b']; w=where((b[0]+b[2])/2,(b[1]+b[3])/2); W[w]+=v['o']; D[w][v['t']]+=v['o']; C[w][v['cap']]+=v['o']
    for n in v['n']: N[w][sh(nets[n])]+=1; A[sh(nets[n])]+=1
s=sum(A.values()); print('by bundle',[(k,round(100*x/s,1)) for k,x in A.most_common(14)])
for w,o in W.most_common(16):
    s=sum(N[w].values()); print(f"{100*o/tot:5.1f}% {w:26s} {dict(D[w])} cap {C[w].most_common(3)} {[(k,round(100*x/s)) for k,x in N[w].most_common(5)]}")
