"""block sizes (cells, mm2, memory mm2) and the wires between blocks of the decoder's chip netlist"""
import json,os,re,sys,collections
D=os.path.expanduser('~/chip/decoder-nangate45-6009c0a/')
st=json.load(open(D+'stat.json'))['modules']; st={k.lstrip('\\'):v for k,v in st.items()}
lib={}
for m in re.finditer(r'cell \((\w+)\) \{\n\s+area : ([\d.]+)',open(os.path.expanduser('~/chip/k196/sta-shape-0.30/macros.lib')).read()): lib[m[1]]=float(m[2])
memo={}
def tot(m):
    if m in memo:return memo[m]
    c=a=mem=0
    for t,n in st[m].get('num_cells_by_type',{}).items():
        t=t.lstrip('\\'); n=n if isinstance(n,(int,float)) else n.get('count',0)
        if t in st: x=tot(t); c+=n*x[0]; mem+=n*x[1]
        elif t in lib: mem+=n*lib[t]
        else: c+=n
    memo[m]=(c,mem); return memo[m]
top={'dec_host','dec_top$dec_host.u_dec'}
rc=[k for k in st if k.startswith('recon_top')]; ts=[k for k in st if k.startswith('tile_engines')]; fc=[k for k in st if k.startswith('fc_top') or k.startswith('fc_plane')]
print('sub tops',rc,ts,fc); top|=set(rc+ts+fc)
mods={};cur=None
for l in open(D+'netlist.v'):
    if l.startswith('module '):
        n=re.match(r'module (\\\S+|\w+)',l)[1].lstrip('\\'); cur=n if n in top else None
        if cur: mods[cur]=[]
    elif l.startswith('endmodule'): cur=None
    if cur: mods[cur].append(l)
for m,ls in mods.items():
    txt=''.join(ls); wid={y[3].strip():(int(y[1]),int(y[2])) for y in re.finditer(r'^  (?:wire|input|output|inout|reg)\s+\[(\d+):(\d+)\]\s+(\\\S+|\w+)\s*;',txt,re.M)}; print(len(wid),'buses'); c,mem=tot(m); print(f'\n=== {m}: {c} cells, memory {mem/1e6:.1f} mm2'); drv=collections.defaultdict(set)
    for x in re.finditer(r'^  (\\\S+|\w+)\s+(\\\S+|\w+)\s+\(\n(.*?)^  \);',txt,re.S|re.M):
        t=x[1].lstrip('\\')
        if t in st: b=x[2].strip().lstrip('\\')
        elif t in lib: b='(mem) '+t
        else: b='(glue)'
        if t in st:
            c,mm=tot(t); print(f'  {b:28s} {c:9d} cells {mm/1e6:7.2f} mm2 mem')
        for net in re.finditer(r'\.(\\\S+ |\w+)\s*\((.*?)\)(?:,\n|\n)',x[3],re.S):
            for w in re.findall(r"\\\S+ (?: ?\[[\d:]+\])?|[A-Za-z_]\w*(?: ?\[[\d:]+\])?",re.sub(r"\d+'[bh]\w+",'',net[2])):
                r=re.search(r'\[(\d+):(\d+)\]$',w)
                base=re.sub(r' ?\[[\d:]+\]$','',w).strip()
                if r:
                    for i in range(int(r[2]),int(r[1])+1): drv[f'{base}[{i}]'].add(b)
                elif base in wid:
                    for i in range(wid[base][1],wid[base][0]+1): drv[f'{base}[{i}]'].add(b)
                else:
                    r=re.search(r' ?\[(\d+)\]$',w)
                    drv[(re.sub(r' ?\[\d+\]$','',w).strip()+f'[{r[1]}]') if r else w.strip()].add(b)
    pair=collections.Counter()
    for n,bs in drv.items():
        bs=sorted(bs)
        if len(bs)>8: continue
        for i in range(len(bs)):
            for j in range(i+1,len(bs)): pair[bs[i],bs[j]]+=1
    print('  wires:'); [print(f'  {v:7d}  {a} -- {b}') for (a,b),v in pair.most_common(30)]
