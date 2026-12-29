#!/usr/bin/env python3
"""gate_census.py <run directory of bin/chip_synth.sh>: the gates of a synthesis by source module (all parameter sets and instances
together) and by kind of cell: flip-flops, XOR (arithmetic), multiplexers, buffers and inverters, the rest. kNAND2; ffs is a count.
docs/gate-census.md (K60-292) is made with it. tools/chip_figures.py gives the same netlist by instance."""
import glob
import json
import os
import re
import sys
from collections import defaultdict
if len(sys.argv) != 2 or sys.argv[1].startswith('-'):
    sys.exit(__doc__)
R = os.path.join(sys.argv[1], '')
d=json.load(open(R+"stat.json"))["modules"]
N=0.798
cls=[("ff",r"^DFF|^DLH|^CLKGATE"),("xor",r"^X(N)?OR|^FA|^HA"),("mux",r"^MUX"),("buf",r"^BUF|^CLKBUF|^INV"),("and",r".*")]
area={}
for f in glob.glob(R+"lib/*.lib"):
    c=None
    for l in open(f):
        m=re.match(r'\s*cell\s*\(\s*"?([^")\s]+)',l)
        if m:c=m.group(1)
        m=re.match(r'\s*area\s*:\s*([\d.]+)',l)
        if m and c and c not in area: area[c]=float(m.group(1))
T=defaultdict(lambda:defaultdict(float))
for k,v in d.items():
    s=k.lstrip("\\").split("$")[0]
    if s=="paramod" or not s: s=k[:40]
    T[s]["n"]+=1
    for c,n in v["num_cells_by_type"].items():
        a=area.get(c)
        if a is None: T[s]["macro"]+=n; continue
        for nm,p in cls:
            if re.match(p,c): break
        T[s][nm]+=a*n/N/1000; T[s]["tot"]+=a*n/N/1000
        if c.startswith("DFF"): T[s]["ffn"]+=n
print("%-16s %4s %8s %7s %7s %7s %7s %7s %7s"%("module","n","kNAND2","ffs","ff","xor","mux","inv/buf","and/or"))
S=defaultdict(float)
for s,v in sorted(T.items(),key=lambda x:-x[1]["tot"]):
    if v["tot"]>3: print("%-16s %4d %8.1f %7d %7.1f %7.1f %7.1f %7.1f %7.1f"%(s,v["n"],v["tot"],v["ffn"],v["ff"],v["xor"],v["mux"],v["buf"],v["and"]))
    for a,b in v.items(): S[a]+=b
print("sum",{a:round(b,1) for a,b in S.items()})
