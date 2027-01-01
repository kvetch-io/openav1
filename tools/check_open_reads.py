#!/usr/bin/env python3
"""Report every place in the RTL whose result the language leaves open and that nobody has judged (K60-293, BUG-121): a select whose index can, by its width alone, point past the end of an array or a
vector, and a division or modulo by something that can be 0.

    python3 tools/check_open_reads.py [-G NAME=VALUE ..] [tree]     # the decoder in the chip's form, 7 s; exit 1 if a place is not judged, 2 if slang cannot read the RTL
    python3 tools/check_open_reads.py --test                        # planted places that have to be found, and some that must not
    python3 tools/check_open_reads.py --list [tree]                 # all places, for tools/open_reads.tsv
    python3 tools/check_open_reads.py --ast ast.json [tree]         # the same from a file that slang has written already (tools/chip_equal)

What such a read gives is open, and such a write does nothing: simulators and synthesis tools each choose for themselves, so what was simulated need not be what is built. BUG-121: wbase[2'(i)] with an int i is
wbase[-2] for i = 2. Verilator read word 2, the chip's front end took anything.
tools/open_reads.tsv holds the places that somebody has judged, each with the reason why it does no harm. A place is the same only with the same file, module, size, range of the index, select and text of its whole line:
when any of these changes it has to be judged again. What a reason rests on can stand in other lines, and a change there is NOT noticed.
A new place: run --list, judge it, and add its line with the reason (the line number is not part of it). The reasons are from reading, not proven.
The range of an index is worked out from widths, constants, loop bounds and the usual operators only. Parameters: those bin/chip_synth.sh gives a decoder, and REF_CACHE=16; code that only other parameters, or a build without
CHIP, would use is not seen."""
import argparse,atexit,collections,contextlib,glob,io,json,os,re,shutil,signal,subprocess,sys
HERE=os.path.dirname(os.path.abspath(__file__)); sys.setrecursionlimit(1000000)
def read(f): return {tuple(l.split('\t')[:7]):(l.split('\t')+['']*8)[7] for l in open(f).read().splitlines()[1:]}
def key_of(l): x=l.split('\t'); return (os.path.basename(x[0].split(':')[0]),*x[1:7])
def unjudged(lines,f): old=read(f); return [l for l in lines if not old.get(key_of(l),'').strip()]
def find_slang(t):
    for d in (os.path.expanduser('~/toolchains/tc-chip/oss-cad-suite/bin'),t+'/toolchain/oss-cad-suite/bin',os.path.expanduser('~/openav1/toolchain/oss-cad-suite/bin')):      # as bin/chip_synth.sh
        if os.path.exists(d+'/slang'): return d+'/slang'
    return shutil.which('slang') or sys.exit('check_open_reads: no slang')
def scratch(t):
    """a directory of this process under build/, removed at the end, also after a signal. What a killed run has left goes with the next run"""
    b=t+'/build'; os.makedirs(b,exist_ok=True)
    for x in glob.glob(b+'/open_reads.*'):
        if not os.path.exists('/proc/'+x.rsplit('.',1)[1]): shutil.rmtree(x,ignore_errors=True)
    d=f'{b}/open_reads.{os.getpid()}'; os.makedirs(d,exist_ok=True); atexit.register(shutil.rmtree,d,True)
    for g in (signal.SIGTERM,signal.SIGHUP,signal.SIGINT): signal.signal(g,lambda n,_:sys.exit(128+n))
    return d
def places(slang,args,files,t,d):
    """the list: its head, and a line for each place"""
    f=f'{d}/ast.json'; q=subprocess.Popen([slang,*args,'--allow-use-before-declare','--ast-json',f,'--ast-json-source-info',*files],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,cwd=t)
    atexit.register(lambda:q.poll() is None and q.kill()); o=q.communicate()[0]
    if q.returncode or not os.path.exists(f): print(o[-2000:],'check_open_reads: slang cannot read the RTL',sep='\n'); sys.exit(2)
    return walked(f,t,f)
def walked(f,t,rm=None):
    global T,TREE; T=json.load(open(f)); TREE=t
    if rm: os.remove(rm)
    for x in (PAR,ALIAS,LOOP,ENUM,src,out,INIT): x.clear()
    n_all[:]=[0,0]; first(T); walk(T,''); line=lambda f,l:' '.join(src[f][l-1].split())
    return [f'{n_all[0]} selects looked at, {n_all[1]} with a type not understood; {len(out)} places whose index can pass the end by its width, or that divide by what can be 0']+['\t'.join(map(str,(f'{f}:{l}:{c}',x[0],'division' if x[4] is None else 'array' if x[4] else 'vector',f'{x[2][0]}..{x[2][1]}',f'index {x[3][0]}..{x[3][1]}',x[1].replace('\t',' '),line(f,l)))) for (f,l,c),x in sorted(out.items())]
PAR={}; ALIAS={}; LOOP={}; ENUM={}; src={}; out=collections.OrderedDict(); n_all=[0,0]
def num(s):
    m=re.fullmatch(r"\d*'s?([dhbo])([0-9a-fA-F]+)",str(s))
    return int(s) if re.fullmatch(r'-?\d+',str(s)) else int(m[2],{'d':10,'h':16,'b':2,'o':8}[m[1]]) if m else None
def key(s): return str(s).split(' ')[0]
def first(n):
    if isinstance(n,dict):
        k=n.get('kind')
        if k in('Parameter','EnumValue','Genvar','Specparam') and 'value' in n: PAR[str(n['addr'])]=n['value']
        if k=='TypeAlias': ALIAS[str(n['addr'])]=n.get('target') or n.get('type')
        for v in n.values(): first(v)
    elif isinstance(n,list):
        for v in n: first(v)
def strip(t):       # an alias in front -> what it stands for, the dimensions kept in order: the new ones are outside
    t=str(t)
    for _ in range(9):
        m=re.match(r'(\d{8,}) [\w:.$]+(.*)$',t)
        if not m or m[1] not in ALIAS or not isinstance(ALIAS[m[1]],str): return t
        b=ALIAS[m[1]]; d=m[2]; t=b+d if not d or '$' not in b else b.replace('$','$'+d.lstrip('$'),1)
        if d and '$' not in d and re.search(r'\]$',b): x=re.match(r'(.*?)((?:\[[^\]]*\])+)$',b); t=x[1]+d+x[2] if x else b+d
    return t
def bits(t):        # how many bits a packed type has, records too; None: not understood
    t=strip(t).strip(); m=re.match(r'(struct|union) packed(?: signed| unsigned| tagged)?\{',t)
    if re.match(r'(int|integer)\b',t) and '[' not in t: return 32
    if m:
        k=i=m.end(); d=1; f=[]
        while d:
            c=t[i]; d+=(c=='{')-(c=='}')
            if c==';' and d==1: f.append(t[k:i]); k=i+1
            i+=1
        w=[bits(x.rsplit(' ',1)[0]) for x in f]
        if None in w: return None
        n=sum(w) if m[1]=='struct' else max(w); t=t[i:]
    elif re.match(r'(logic|bit|reg|enum)\b',t):
        e=re.match(r'enum (.*?)\{',t)
        if e: return bits(e[1])
        n=1
    else: return None
    if '$[' in t: return None
    for a,b in re.findall(r'\[(-?\d+):(-?\d+)\]',t): n*=abs(int(a)-int(b))+1
    return n
def dims(t):
    """(elements of the outermost dimension, unpacked or not)"""
    t=strip(t)
    if re.search(r'\$\[[^{}]*$',t): u=re.findall(r'\[(-?\d+):(-?\d+)\]',t.split('$')[-1]); return (sorted(map(int,u[0])),True) if u else (None,True)
    if '{' in t or re.match(r'int',t):
        x=re.match(r'.*\}([^}]*)$',t,re.S); p=re.findall(r'\[(-?\d+):(-?\d+)\]',x[1]) if x else []
        if p: return (sorted(map(int,p[0])),False)
        b=bits(t); return ([0,b-1],False) if b else (None,False)
    p=re.findall(r'\[(-?\d+):(-?\d+)\]',t); return (sorted(map(int,p[0])),False) if p else (None,False)
def width(t):
    t=strip(t); s=' signed' in t
    if re.match(r'(int|integer)\b',t): return 32,True
    if re.match(r'(byte)\b',t): return 8,True
    if '$[' in t: return None,s
    w=1
    for a,b in re.findall(r'\[(-?\d+):(-?\d+)\]',t): w*=abs(int(a)-int(b))+1
    return (w,s) if re.match(r'(logic|bit|reg|enum)',t) else (None,s)
def full(t):
    w,s=width(t)
    if w is None: return (0,1<<40)
    return (-(1<<w-1),(1<<w-1)-1) if s else (0,(1<<w)-1)
def fit(r,t): f=full(t); return r if f[0]<=r[0] and r[1]<=f[1] else f
def rng(e):
    k=e.get('kind'); t=e.get('type','int'); c=num(e.get('constant')) if e.get('constant') is not None else None
    if c is not None: return (c,c)
    if k in('IntegerLiteral','UnbasedUnsizedIntegerLiteral'): c=num(e.get('value')); return (c,c) if c is not None else full(t)
    if k in('NamedValue','HierarchicalValue'):
        a=key(e['symbol'])
        if a in LOOP: return LOOP[a]
        if a in PAR and num(PAR[a]) is not None: c=num(PAR[a]); return (c,c)
        return full(t)
    if k=='Conversion': return fit(rng(e['operand']),t)
    if k=='ConditionalOp': a,b=rng(e['left']),rng(e['right']); return (min(a[0],b[0]),max(a[1],b[1]))
    if k=='Concatenation' or k=='Replication': 
        if k=='Concatenation':
            hi=0; lo=0
            for o in e.get('operands',[]):
                w,_=width(o['type']); r=rng(o)
                if w is None or r[0]<0: return full(t)
                hi=(hi<<w)|r[1]; lo=(lo<<w)|r[0]
            return (lo,hi)
        return full(t)
    if k=='BinaryOp':
        a,b,o=rng(e['left']),rng(e['right']),e['op']; r=None
        if o=='Add': r=(a[0]+b[0],a[1]+b[1])
        elif o=='Subtract': r=(a[0]-b[1],a[1]-b[0])
        elif o=='Multiply': x=[i*j for i in a for j in b]; r=(min(x),max(x))
        elif o=='Divide' and b[0]>0 and a[0]>=0: r=(a[0]//b[1],a[1]//b[0])
        elif o=='Mod' and b[0]>0 and a[0]>=0: r=(0,min(a[1],b[1]-1))
        elif o=='BinaryAnd' and a[0]>=0 and b[0]>=0: r=(0,min(a[1],b[1]))
        elif o in('BinaryOr','BinaryXor') and a[0]>=0 and b[0]>=0: r=(0,(1<<max(a[1],b[1]).bit_length())-1)
        elif o in('LogicalShiftLeft','ArithmeticShiftLeft') and a[0]>=0 and 0<=b[0]<=b[1]<40: r=(a[0]<<b[0],a[1]<<b[1])
        elif o in('LogicalShiftRight','ArithmeticShiftRight') and a[0]>=0 and b[0]>=0: r=(a[0]>>min(b[1],99),a[1]>>b[0])
        elif re.search('Equal|Less|Greater|Logical(And|Or)|Implication',o): r=(0,1)
        return fit(r,t) if r else full(t)
    return full(t)
def text(n):
    f=n['source_file_start']; L=src.setdefault(f,open(f'{TREE}/{f}').read().split('\n')); a,b=n['source_line_start'],n['source_line_end']
    return L[a-1][n['source_column_start']-1:n['source_column_end']-1] if a==b else L[a-1][n['source_column_start']-1:].strip()+' ..'
def note(n,mod,size,r,un):
    k=(n['source_file_start'],n['source_line_start'],n['source_column_start']); x=out.setdefault(k,[mod,text(n),size,r,un,set()]); x[5].add((tuple(size),r))
    if r[1]-size[1]>x[3][1]-x[2][1]: x[2],x[3]=size,r
def loop(n):
    s=n.get('stopExpr') or {}; l=s.get('left',{}); r=s.get('right',{})
    while l.get('kind')=='Conversion': l=l['operand']
    if s.get('kind')!='BinaryOp' or l.get('kind')!='NamedValue': return
    a=key(l['symbol']); i=INIT.get(a); b=rng(r)
    if i is None: i=(0,0)
    if s['op']=='LessThan': LOOP[a]=(min(i[0],b[1]-1) if i[0]<=b[1]-1 else i[0],max(b[1]-1,i[0]))
    elif s['op']=='LessThanEqual': LOOP[a]=(i[0],max(b[1],i[0]))
    elif s['op'] in('GreaterThanEqual','GreaterThan'): LOOP[a]=(b[0]+(s['op']=='GreaterThan'),i[1])
INIT={}
def walk(n,mod):
    if isinstance(n,list):
        for v in n: walk(v,mod)
        return
    if not isinstance(n,dict): return
    k=n.get('kind')
    if k=='InstanceBody': mod=str(n.get('definition','? ?')).split(' ')[-1]
    if k=='Variable' and isinstance(n.get('initializer'),dict): INIT[str(n['addr'])]=rng(n['initializer'])
    if k=='ForLoop':
        for v in n.get('loopVars',[]):
            if isinstance(v,dict) and isinstance(v.get('initializer'),dict): INIT[str(v.get('addr'))]=rng(v['initializer'])
        for v in n.get('initializers',[]):
            if isinstance(v,dict) and v.get('kind')=='Assignment' and v['left'].get('kind')=='NamedValue': INIT[key(v['left']['symbol'])]=rng(v['right'])
        loop(n)
    if k=='ElementSelect':
        d,un=dims(n['value']['type'])
        if d:
            n_all[0]+=1; r=rng(n['selector'])
            if r[0]<d[0] or r[1]>d[1]: note(n,mod,d,r,un)
        else: n_all[1]+=1
    if k=='RangeSelect' and n.get('selectionKind')!='Simple':
        d,un=dims(n['value']['type'])
        if d:
            n_all[0]+=1; r=rng(n['left']); w=rng(n['right'])[1]; r=(r[0],r[1]+w-1) if n['selectionKind']=='IndexedUp' else (r[0]-w+1,r[1])
            if r[0]<d[0] or r[1]>d[1]: note(n,mod,d,r,un)
        else: n_all[1]+=1
    if k=='BinaryOp' and n.get('op') in ('Divide','Mod') and n.get('constant') is None:
        b=rng(n['right'])
        if b[0]<=0<=b[1]: note(n,mod,[1,max(1,b[1])],b,None)
    for v in n.values(): walk(v,mod)
def verdict(l,f):
    new=unjudged(l[1:],f); print(f'{l[0]}; {len(l)-1-len(new)} judged, {len(new)} not'); [print('%Error: NOT JUDGED '+x.replace('\t','  ')) for x in new]; here={key_of(x) for x in l[1:]}
    old=[k for k in read(f) if k not in here]; old and print(f'{len(old)} judged places are not in this RTL any more, with these parameters: '+', '.join(f'{k[0]} {k[5]}' for k in old[:8]))
    return bool(new) or ' 0 with a type' not in l[0]
CASES=[     # what, the line, how many places it has
 ('BUG-121: a narrow cast of an int keeps its sign',"for (int i = 0; i < 8; i++) y[i] <= w4[s ? 2'(i >> 1) : 2'(i)];",1),('the same, unsigned',"for (int i = 0; i < 8; i++) y[i] <= w4[s ? i[2:1] : i[1:0]];",0),
 ('a read one past the end',"y[0] <= w3[a];",1),('a write one past the end',"m3[a] <= d;",1),('the same index, and a word for each value',"y[0] <= w4[a];",0),('a loop one too far',"for (int i = 0; i <= 3; i++) y[i] <= w3[i];",1),('a loop to the end',"for (int i = 0; i < 3; i++) y[i] <= w3[i];",0),
 ('a negative index',"y[0] <= w4[int'(a) - 1];",1),('a part that ends behind the vector',"d8 <= v[8 * a +: 8];",1),('a part inside it',"d8 <= v[8 * a[0] +: 8];",0),('a part counted down, in front of bit 0',"d8 <= v[a -: 8];",1),
 ('a division by a signal',"d8 <= v[7:0] / 8'(a);",1),('a modulo by a signal',"d8 <= v[7:0] % 8'(a);",1),('a division by a constant',"d8 <= v[7:0] / 8'd3;",0),('a division by something that is never 0',"d8 <= v[7:0] / (8'(a) + 8'd1);",0)]
def test():
    t=os.path.dirname(HERE); slang=find_slang(t); d=scratch(t); bad=0
    def say(ok,x): nonlocal bad; bad+=not ok; print('ok  ' if ok else 'BAD ',x)
    def mk(l): open(d+'/x.sv','w').write(f"module x(input logic clk, s, input logic [1:0] a, input logic [3:0] d, input logic [3:0][3:0] w4, input logic [3:0] w3 [3], input logic [23:0] v, output logic [7:0][3:0] y, output logic [3:0] m3 [3], output logic [7:0] d8);\n  always_ff @(posedge clk) begin\n    {l}\n  end\nendmodule\n"); return places(slang,['--top','x'],['x.sv'],d,d)
    for what,l,n in CASES: p=mk(l); say(len(p)-1==n and all(x.startswith('x.sv:3:') for x in p[1:]),f'{what}: {len(p)-1} of {n}')
    f=d+'/judged.tsv'; l=CASES[2][1]; p=mk(l); row=lambda w:open(f,'w').write('head\n'+'\t'.join((*key_of(p[1]),w))+'\n')
    row(''); say(unjudged(p[1:],f),'listed without a reason: not judged'); row('a is never 3'); say(not unjudged(p[1:],f),'listed with a reason: judged')
    say(not unjudged(mk('\n    '.join(('',l)))[1:],f),'the same line further down: still judged'); say(unjudged(mk('if (s) '+l)[1:],f),'the line has changed around it: not judged'); say(unjudged(mk(l.replace('w3[a]','w3[a + 2\'d1]'))[1:],f),'another index: not judged')
    quiet=lambda:contextlib.redirect_stdout(io.StringIO())       # its %Error is no error here
    with quiet(): r0=verdict(p,f); row(''); r1=verdict(p,f)
    say(not r0,'exit 0 if all is judged'); say(r1,'exit 1 if not')
    print(f'check_open_reads --test: {bad} bad'); return bad
def main():
    p=argparse.ArgumentParser(description=__doc__,formatter_class=argparse.RawDescriptionHelpFormatter); p.add_argument('tree',nargs='?',default=os.path.dirname(HERE)); p.add_argument('-G',action='append',default=[]); p.add_argument('--test',action='store_true'); p.add_argument('--list',action='store_true'); p.add_argument('--ast'); a=p.parse_args()
    if a.test: return test()
    t=os.path.abspath(a.tree)
    if a.ast: l=walked(a.ast,t)
    else:
        sh=open(t+'/bin/chip_synth.sh').read(); i=sh.index('top=dec_host'); g=dict(x.split('=') for l in re.findall(r'^ *params\+?=\(([^)]+)\)',sh[i:sh.index('\nelse',i)],re.M) for x in l.split()); g.setdefault('REF_CACHE','16'); g.update(x.split('=') for x in a.G)
        l=places(find_slang(t),['-D','SYNTHESIS','-D','CHIP','--top','dec_host']+[x for k,v in g.items() for x in ('-G',f'{k}={v}')],sorted(glob.glob('rtl/*.sv',root_dir=t)+glob.glob('synth/chip/*.sv',root_dir=t)),t,scratch(t))
    if a.list: print('\n'.join(l)); return 0
    return verdict(l,HERE+'/open_reads.tsv')
if __name__=='__main__': sys.exit(bool(main()))
