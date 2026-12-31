#!/usr/bin/env python3
"""chip_text_check.py <run dir> [--store DIR] [--jobs N] [--yosys BIN]: is the text each module was synthesised from the module it was written from? (K60-309)
chip_canon (synth/chip/chip_canon.cc) writes every module anew and tools/chip_modules.py may shuffle it, so a mistake there would change the circuit without a
word. The other side is <dir>/front/raw.il, which yosys' own write_rtlil wrote just before chip_canon ran. The text is the one in the store that yosys was given,
read by yosys and written again. Both are parsed here and put on each other, cell by cell: a net with a public name is the net of that name, a net's driver is the
driver of its partner, a cell's inputs are its partner's inputs, and so on from the public names back until nothing is left. Every pair is compared in full (type,
name, parameters, attributes but the source line, widths, connections, start values, memories), each cell and net has one partner only, and no cell may be left over.
So PASS is no matter of sums or luck: it is the pairing itself. Exit 1 and one line for each module that is not its own text."""
import argparse, pathlib, re, subprocess, sys, tempfile
from concurrent.futures import ProcessPoolExecutor
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from chip_modules import BODY, STORE, YOSYS, short

TOK = re.compile(r'\{|\}|\[[-\d:]+\]|\d+\'s?[01xzm-]*|"(?:[^"\\]|\\.)*"|\$\S+|\\\S+|-?\d+')


class Diff(Exception): pass


def const(t):
    if "'" in t:
        w, b = t.split("'"); b = b.lstrip('s'); bits = list(reversed(b)) or ['x']; pad = '0' if bits[-1] == '1' else bits[-1]
        return bits[:int(w)] + [pad] * (int(w) - len(bits))
    if t[0] == '"': raise Diff(f'a string as a signal: {t}')
    return [str(int(t) >> i & 1) for i in range(32)]


class Module:
    def __init__(s, text):
        s.wires, s.cells, s.mems, s.par = {}, {}, {}, {}; L = text.split('\n'); i = 0; at = {}; cons = []
        while not L[i].startswith('module '):
            if L[i].startswith('attribute ') and L[i].split(' ')[1] not in ('\\src', '\\top', '\\hdlname', '\\keep_hierarchy', '\\dynports', '\\library', '\\cells_not_processed'): raise Diff(f'the module has an attribute that the text does not carry: {L[i]}')
            i += 1
        s.name = L[i][7:]; i += 1
        while L[i] != 'end':
            l = L[i].strip(); i += 1
            if l.startswith('attribute '): k, v = l[10:].split(' ', 1); at[k] = v; continue
            w = l.split(' ')
            if w[0] == 'wire':
                o = dict(width=1, offset=0); f = []; j = 1
                while j < len(w) - 1:
                    if w[j] in ('width', 'offset', 'input', 'output', 'inout'): o[w[j]] = int(w[j + 1]); j += 2
                    else: f.append(w[j]); j += 1
                s.wires[w[-1]] = (o['width'], o['offset'], tuple(k for k in ('input', 'output', 'inout') if k in o), tuple(sorted(f)), at)
            elif w[0] == 'memory': s.mems[w[-1]] = (tuple(w[1:-1]), at)
            elif w[0] == 'cell':
                p, c = {}, {}
                while L[i] != '  end':
                    x = L[i].strip().split(' ', 2); i += 1
                    if x[0] == 'parameter':
                        if x[1] in ('signed', 'real'): y = x[2].split(' ', 1); p[y[0]] = x[1] + ' ' + y[1]
                        else: p[x[1]] = x[2]
                    elif x[0] == 'connect': c[x[1]] = x[2]
                    else: raise Diff(f'not understood: {L[i - 1]}')
                i += 1
                if w[2] in s.cells: raise Diff(f'two cells {w[2]}')
                s.cells[w[2]] = (w[1], p, c, at)
            elif w[0] == 'connect': cons.append(l[8:])
            elif l: raise Diff(f'not understood: {l}')
            at = {}
        s.lhs = []                                            # the bits that a `connect` drives
        for c in cons:
            t = s.sig(c, two=True); s.lhs += t[0]
            for a, b in zip(*t): s.join(a, b)
        s.port = {n: {p: [s.find(b) for b in s.sig(v)] for p, v in c[2].items()} for n, c in s.cells.items()}
        s.init = {}
        for n, w in s.wires.items():
            if '\\init' in w[4]:
                for k, v in enumerate(const(w[4]['\\init'])[:w[0]]):
                    if v in '01':
                        b = s.find((n, k))
                        if s.init.setdefault(b, v) != v: raise Diff(f'two start values on {n}')

    def sig(s, t, two=False):
        out = []; stack = []; prev = None
        for x in TOK.findall(t):
            if x == '{': stack.append([]); prev = None; continue
            if x == '}': v = [b for q in reversed(stack.pop()) for b in q]
            elif x[0] == '[':
                r = [int(q) for q in x[1:-1].split(':')]; v = prev[r[-1]:r[0] + 1]; tgt = stack[-1] if stack else out; tgt[-1] = v; prev = v
                if len(v) != r[0] - r[-1] + 1: raise Diff(f'a slice outside its wire: {t}')
                continue
            elif x[0] in '$\\':
                if x not in s.wires: raise Diff(f'no wire {x}')
                v = [(x, k) for k in range(s.wires[x][0])]
            else: v = const(x)
            (stack[-1] if stack else out).append(v); prev = v
        if stack or len(out) != (2 if two else 1): raise Diff(f'signal not understood: {t}')
        if two and len(out[0]) != len(out[1]): raise Diff(f'widths differ: connect {t}')
        return out if two else out[0]

    def find(s, b):
        r = b
        while r in s.par: r = s.par[r]
        while b in s.par and s.par[b] != r: s.par[b], b = r, s.par[b]
        return r

    def join(s, a, b):
        a, b = s.find(a), s.find(b)
        if a == b: return
        if isinstance(a, str) and isinstance(b, str): raise Diff(f'constants {a} and {b} on one net')
        if isinstance(a, str): a, b = b, a
        s.par[a] = b


def is_out(t, q):
    """is q an output of yosys' cell type t? (the types that there are between proc and the first opt)"""
    return q == '\\DATA' and t.startswith('$memrd') or q in ('\\Y', '\\Q') or q == '\\RD_DATA' or q in ('\\X', '\\CO') and t in ('$alu', '$fa', '$lcu')


def compare(ta, tb, kids, outs):
    """raises Diff unless the module tb (the text) is the module ta; kids: {type in the text: type in the design}; outs: {type: output ports} of the submodules"""
    A, B = Module(ta), Module(tb); priv = lambda n: n[0] == '$'; bare = lambda at, *no: {k: v for k, v in at.items() if k != '\\src' and k not in no}
    pa, pb = ({n: w for n, w in M.wires.items() if not priv(n)} for M in (A, B))
    if set(pa) != set(pb): raise Diff(f'public wires differ: {sorted(set(pa) ^ set(pb))[:3]}')
    for n in pa:
        if (*pa[n][:4], bare(pa[n][4])) != (*pb[n][:4], bare(pb[n][4])): raise Diff(f'wire {n}: {pa[n][:4]} {pa[n][4]} / {pb[n][:4]} {pb[n][4]}')
    for n, w in A.wires.items():
        if priv(n) and bare(w[4], '\\init', '\\hdlname', '\\unused_bits'): raise Diff(f'private wire {n} has attributes that the text cannot carry: {bare(w[4])}')

    def drivers(M, isb):
        d = {}
        for n, (t, p, c, at) in M.cells.items():
            o = outs[kids[t] if isb and t in kids else t] if (t in kids if isb else t in outs) else outs.get(t)
            for q, bits in M.port[n].items():
                if (q in o) if o is not None else is_out(t, q):
                    for k, b in enumerate(bits):
                        if b in d: raise Diff(f'net {b} with two drivers')
                        d[b] = (n, q, k)
        return d
    # which side of a `connect` drives the other does not show in the nets above, but yosys goes by it
    for b in B.lhs:
        if isinstance(b, str) or 'input' in B.wires[b[0]][2]: raise Diff(f'the text drives {b}, an input or a constant')
    if len(set(B.lhs)) != len(B.lhs): raise Diff('the text drives a net twice')
    raw = {b for n, (t, p, c, at) in B.cells.items() for q, v in c.items() if ((q in outs[kids.get(t, t)]) if kids.get(t, t) in outs else is_out(t, q)) for b in B.sig(v)}
    if raw & set(B.lhs): raise Diff(f'the text drives {sorted(raw & set(B.lhs))[0]}, which is the output of a cell')
    da, db = drivers(A, False), drivers(B, True); na, nb, ca, cb, ma, mb = {}, {}, {}, {}, {}, {}; todo = []

    def put(x, y, X, Y, what):
        if X.get(x, y) != y or Y.get(y, x) != x: raise Diff(f'{what} {x} / {y}, but {X.get(x)} / {Y.get(y)}')
        if x in X: return False
        X[x] = y; Y[y] = x; return True

    def net(x, y, why):
        if isinstance(x, str) or isinstance(y, str):
            if x != y: raise Diff(f'{why}: {x} / {y}')
            return
        if put(x, y, na, nb, f'{why}: net'):
            if A.init.get(x) != B.init.get(y): raise Diff(f'{why}: start value {A.init.get(x)} / {B.init.get(y)}')
            u, v = da.get(x), db.get(y)
            if (u is None) != (v is None) or u and u[1:] != v[1:]: raise Diff(f'{why}: driver {u} / {v}')
            if u: cell(u[0], v[0])

    def mem(x, y):
        if priv(x) != priv(y) or not priv(x) and x != y: raise Diff(f'memory {x} / {y}')
        if put(x, y, ma, mb, 'memory'):
            u, v = A.mems[x], B.mems[y]
            if u[0] != v[0] or not priv(x) and bare(u[1]) != bare(v[1]): raise Diff(f'memory {x} / {y}: {u} / {v}')
            ku, kv = ({(c[0], c[1].get('\\PORTID'), c[1].get('\\PRIORITY')): n for n, c in M.cells.items() if '\\MEMID' in c[1] and c[1]['\\MEMID'].strip('"').replace('\\\\', '\\') == z and not c[0].startswith('$memrd')} for M, z in ((A, x), (B, y)))
            if set(ku) != set(kv): raise Diff(f'memory {x}: writers {sorted(map(str, ku))[:4]} / {sorted(map(str, kv))[:4]}')
            for k in ku: cell(ku[k], kv[k])

    def cell(x, y):
        if put(x, y, ca, cb, 'cell'): todo.append((x, y))
    for n in pa:
        for k in range(pa[n][0]): net(A.find((n, k)), B.find((n, k)), f'{n} [{k}]')
    ua, ub = ({n for n in M.cells if not priv(n)} for M in (A, B))
    if ua != ub: raise Diff(f'named cells differ: {sorted(ua ^ ub)[:3]}')
    for n in ua: cell(n, n)
    for n in set(A.mems) | set(B.mems):
        if not priv(n):
            if n not in A.mems or n not in B.mems: raise Diff(f'memory {n} on one side')
            mem(n, n)
    while todo:
        x, y = todo.pop(); (tx, px, cx, ax), (ty, py, cy, ay) = A.cells[x], B.cells[y]
        if tx != kids.get(ty, ty): raise Diff(f'cell {x}: type {tx} / {kids.get(ty, ty)}')
        if priv(x) != priv(y) or not priv(x) and x != y: raise Diff(f'cell {x} / {y}')
        if '\\MEMID' in px and '\\MEMID' in py: mem(*(p['\\MEMID'].strip('"').replace('\\\\', '\\') for p in (px, py)))
        u, v = ({k: q for k, q in p.items() if k != '\\MEMID'} for p in (px, py))
        if u != v or set(px) != set(py): raise Diff(f'cell {x} ({tx}): parameters {dict(set(u.items()) ^ set(v.items()))}')
        if bare(ax) != bare(ay): raise Diff(f'cell {x} ({tx}): attributes {bare(ax)} / {bare(ay)}')
        if set(cx) != set(cy): raise Diff(f'cell {x} ({tx}): ports {sorted(set(cx) ^ set(cy))}')
        for q in cx:
            s, t = A.port[x][q], B.port[y][q]
            if len(s) != len(t): raise Diff(f'cell {x} ({tx}) {q}: {len(s)} / {len(t)} bits')
            for k, (g, h) in enumerate(zip(s, t)): net(g, h, f'cell {x} ({tx}) {q} [{k}]')
    for M, c, what in ((A, ca, 'the design'), (B, cb, 'the text')):
        left = [n for n in M.cells if n not in c]
        if left: raise Diff(f'{len(left)} cells of {what} without a partner, first {left[0]} ({M.cells[left[0]][0]})')
    if len(A.mems) != len(ma) and any(n not in ma for n in A.mems if any(c[1].get('\\MEMID', '').strip('"') == n for c in A.cells.values())): raise Diff('a memory without a partner')
    if any(n not in mb for n in B.mems): raise Diff('a memory of the text without a partner')
    return len(ca), len(na)


def job(a):
    name, base, kids, raw, text, outs, binary = a
    try:
        with tempfile.TemporaryDirectory() as t:
            r = subprocess.run([binary, '-q', '-p', f'read_rtlil {text}; write_rtlil {t}/b.il'], capture_output=True, text=True)
            if r.returncode: return name, f'yosys does not read the text: {r.stderr[-200:]}', 0, 0
            back = {x[1]: x[0] for x in BODY.finditer(open(f'{t}/b.il').read())}
        c, n = compare(open(raw).read(), back['\\' + base], {f'\\{short(k).split("$")[0]}$kid{i}': k for i, k in enumerate(kids)}, outs)
        return name, None, c, n
    except Diff as e: return name, str(e), 0, 0


def main():
    p = argparse.ArgumentParser(); p.add_argument('out'); p.add_argument('--store', default=STORE); p.add_argument('--jobs', type=int, default=4); p.add_argument('--yosys', default=YOSYS); a = p.parse_args()
    out = pathlib.Path(a.out).resolve(); outs = {}; mods = [l.split('\t') for l in (out / 'front/modules.tsv').read_text().splitlines()]; unit = {l.split('\t')[0]: l.split('\t')[1] for l in (out / 'units.tsv').read_text().splitlines()[1:]}
    with tempfile.TemporaryDirectory(dir=out) as t:
        seen = {}
        for i, x in enumerate(BODY.finditer((out / 'front/raw.il').read_text())):
            outs[x[1]] = set(re.findall(r'^  wire .*\b(?:output|inout) \d+ .*?(\S+)$', x[0], re.M)); seen[x[1]] = f'{t}/{i}.il'; pathlib.Path(seen[x[1]]).write_text(x[0])
        if set(m[0] for m in mods) != set(short(k) and '\\' + k for k in unit): sys.exit('chip_text_check: units.tsv and the design do not hold the same modules')
        J = [(n, b, k.split(' ') if k else [], seen[n], str(pathlib.Path(a.store) / unit[short(n)] / 'in.il'), outs, a.yosys) for n, b, f, k in mods]
        with ProcessPoolExecutor(a.jobs) as ex: R = list(ex.map(job, J))
    bad = [r for r in R if r[1]]
    for n, e, _, _ in bad: print(f'chip_text_check: {short(n)} IS NOT ITS TEXT: {e[:400]}')
    print(f'chip_text_check: {"FAIL" if bad else "PASS"}: {len(R) - len(bad)} of {len(R)} modules are the texts they were synthesised from; {sum(r[2] for r in R)} cells and {sum(r[3] for r in R)} nets put on each other')
    sys.exit(bool(bad))


if __name__ == '__main__': main()
