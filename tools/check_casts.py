#!/usr/bin/env python3
"""Report size casts and indices that a reader of SystemVerilog is known to misread (K60-293). sv2v 0.0.13, through which the RTL gets its second reading (tools/chip_equal), took two forms for something else than
the language says; Verilator, Icarus and slang agree against it. The RTL is written so that no reader can:
  sign    N'(a[i]), a an array of signed vectors that is also a port or handed on as a whole: the element may lose its sign on the way to N bits. Write N'(signed'(a[i])).
  inner   N'(.. M'(x - y) ..), N wider than M, x and y M bits: the inner cast may be dropped, and the difference does not wrap. Write N'(.. {x - y} ..): the braces hold the width and are no
          logic (a mask with ones is a cell, and with one cell more the flow numbers and so maps everything behind it in another way).
And Yosys' own Verilog parser, which reads what sv2v writes:
  index   a[x - 2'd1][p], all of the first index narrow: the parser works it out wider than it is, and it does not wrap (from row 0 no row instead of the last). Write a[{x - 2'd1}][p].
          The parser is only known to do so in arrays of two dimensions; a word and then some of its bits, a[x - 2'd1][31:0], is reported too, so that nobody has to tell them apart.
Read from the text, so it is a net with holes: a narrow cast in a wider sum without a cast around it is not seen. An index with an int, a parameter or a plain number in it is
32 bits wide anyway and not reported. What it misses shows up as DIFFERENT in tools/chip_equal.
Usage: tools/check_casts.py rtl/*.sv | --test     (exit 1 if anything is reported, 2 without a file or with one that is not there)"""
import os,re,sys
WAIVED={('warp_setup.sv','inner'):(4,"the shear's al, be, ga, de are 16-bit values rounded to a multiple of 64: -(-2^17), the one that would wrap, cannot occur")}
W=r"\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)"            # brackets, three deep
def outer(e):
    """an index without what stands in inner indices, braces, casts and calls: those hold their width by themselves"""
    while (x:=re.sub(r"\[[^\[\]]*\]|\{[^{}]*\}|\$?\w+'?"+W,'~',e))!=e: e=x
    return e
def indices(t):
    ints=set(re.findall(r'\b(?:int|integer|genvar)\s+(?:unsigned\s+)?(\w+)',t))|set(re.findall(r'\b(?:localparam|parameter)\b[^=;]*?(\w+)\s*=',t))
    for m in re.finditer(r'(?<![\w$])[A-Za-z_][\w.]*\s*(?=\[)',t):
        i=m.end(); ix=[]
        while t[i:i+1]=='[':
            j=i; n=0
            while j<len(t):
                n+={'[':1,']':-1}.get(t[j],0); j+=1
                if not n: break
            ix.append(t[i+1:j-1]); i=j
        for e in ix[:-1]:
            o=outer(e)
            if re.search(r'[-+*]|<<',o) and not (':' in o and '?' not in o) and not set(re.findall(r"(?<![\w'.])[A-Za-z_]\w*",o))&ints and not re.search(r"(?<![\w'.])\d+(?![\w']|\s*')",o): yield m.start(),m[0].strip()+''.join(f'[{x}]' for x in ix)
def width(w,P):
    try: return int(eval(w,{},P))
    except Exception: return None
def look(t,P):
    t=re.sub(r'//[^\n]*|/\*.*?\*/|"[^"\n]*"',lambda m:re.sub(r'[^\n]',' ',m[0]),t,flags=re.S); P=dict(P); line=lambda i:t[:i].count('\n')+1; r=[]
    for m in re.finditer(r'\b(?:localparam|parameter)\s+(?:int(?:\s+unsigned)?\s+)?(\w+)\s*=\s*([\w+\-* ()]+?)\s*(?=[,;\n)])',t):
        v=width(m[2],P); P.update({m[1]:v} if v is not None else {})
    arr={}; decl=set()
    for m in re.finditer(r'\bsigned\s*\[[^\]]*\]\s*(\w+\s*(?:\[[^\]]*\]\s*)*(?:=[^,;]*)?(?:,\s*\w+\s*(?:\[[^\]]*\]\s*)*(?=[,;)=]))*)',t):
        port=bool(re.search(r'\b(?:input|output)\b[^;,()]*$',t[:m.start()][-60:]))
        for q in re.finditer(r'(\w+)\s*((?:\[[^\]]*\]\s*)+)',m[1]): arr[q[1]]=arr.get(q[1],False) or port; decl.add(m.start(1)+q.start())
    for n in arr:
        if not arr[n]: arr[n]=any(m.start() not in decl for m in re.finditer(rf'(?<![\w.$\'])(?:{n})\b(?!\s*\[)(?!\w)',t)) or bool(re.search(rf'\.{n}\s*[,)]',t))
        if arr[n]:
            for m in re.finditer(rf"\b(\w+)'\(\s*{n}\s*((?:\[(?:[^\[\]]|\[[^\]]*\])*\]\s*)+)\)",t):
                if m[1]!='signed' and ':' not in m[2]: r.append((line(m.start()),'sign',m[0]))
    for m in re.finditer(rf"\b(?=(\w+)'({W}))",t):
        for k in re.finditer(rf"\b(?=(\w+)'({W}))",m[2]):
            if m[1] in ('signed','unsigned') or k[1] in ('signed','unsigned') or re.search(r"'\((?!.*\))",m[2][1:k.start()]) or m[2][:k.start()].count('{')>m[2][:k.start()].count('}') or not re.search(r"(?:[\w)]\s*[-+*]|[?(:]\s*-)\s*[\w(]",re.sub(r'\[[^\]]*\]','',k[2])): continue
            a,b=(32 if x in('int','integer') else width(x,P) for x in (m[1],k[1]))
            if a is None or b is None or a>b: r.append((line(m.start(2)+k.start()),'inner',re.sub(r'\s+',' ',f"{m[1]}'{m[2]}")))
    r+=[(line(i),'index',x) for i,x in indices(t)]
    return sorted(set(r))
def pkg(files):
    P={}
    for f in files:
        for m in re.finditer(r'\b(?:localparam|parameter)\s+(?:int(?:\s+unsigned)?\s+)?(\w+)\s*=\s*([\w+\-* ()]+?)\s*[,;)]',open(f).read()):
            v=width(m[2],P); P.update({m[1]:v} if v is not None else {})
    return P
def test():
    H="module m (input logic signed [23:0] m [2][6], input logic [2:0] a, b);\n localparam int TW = 20;\n logic signed [17:0] w [32], v [32], u [4]; logic [17:0] p [4];\n always_ff @(posedge c) w <= v;\n"
    C=[("x = 39'(m[l][0]);",'sign'),("x[k*TW +: TW] = TW'(w[k]);",'sign'),("x = f ? TW'(v[j]) : 0;",'sign'),("x = 39'(signed'(m[l][0]));",None),("x = TW'(u[1]);",None),("x = TW'(p[1]);",None),
       ("x = 32'(3'(a - b)) + 1;",'inner'),("y = 12'(t + 15'(f ? 7'(h - 7'd1 - c) : c));",'inner'),("x = 32'({a - b});",None),("x = 9'({c, 2'(q + 1)});",None),("x = 15'(f ? {h - c} : c);",None),("x = 15'(f ? (7'h7f & (h - c)) : c);",None),("x = 2'(3'(a - b));",None),("x = 32'(3'(a));",None),("x = TW'($signed(MB'(q[32 + k])));",None),("x = 20'(18'(q ? -q : q));",'inner'),
       ("x = m[a - 3'd1][b];",'index'),("x = m[a.r - 2'(k)][b];",'index'),("m[a + b][7:0] <= c;",'index'),("x = m[{a - 3'd1}][b];",None),("x = m[3'(a - b)][b];",None),("for (int i = 0; i < 2; i++) x = m[i + 1][b];",None),("x = m[a + TW][b];",None),("x = m[a + 1][b];",None),("x = m[b][a - 3'd1];",None),("x = m[a - 3'd1];",None),("logic [a-3'd1:0][3:0] z;",None)]
    bad=0
    for c,w in C:
        g={k for _,k,_ in look(H+' '+c+'\nendmodule\n',{})}; ok=g==({w} if w else set()); bad+=not ok; print('ok  ' if ok else 'BAD ',c,'->',w or 'nothing','' if ok else g)
    return bad
def main():
    if sys.argv[1:]==['--test']: return test()>0
    fs=sys.argv[1:]; miss=[f for f in fs if not os.path.isfile(f)]
    if miss or not fs: print('check_casts:','no such file: '+' '.join(miss) if miss else 'no files given, nothing checked'); return 2
    P=pkg(sorted(fs,key=lambda f:not f.endswith('_pkg.sv'))[:sum(f.endswith('_pkg.sv') for f in fs)]); bad=0; used={}
    for f in fs:
        for l,k,x in look(open(f).read(),P):
            w=(os.path.basename(f),k); used[w]=used.get(w,0)+1
            if w not in WAIVED: bad+=1; print(f'{f}:{l}: {k}: {x}')
    for w,(n,why) in WAIVED.items():
        if any(os.path.basename(f)==w[0] for f in fs) and used.get(w,0)!=n: bad+=1; print(f'{w[0]}: {used.get(w,0)} places of kind {w[1]}, {n} are waived ({why}): look at them again and correct WAIVED')
    return bad>0
if __name__=='__main__': sys.exit(main())
