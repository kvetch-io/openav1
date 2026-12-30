#!/usr/bin/env python3
"""chip_lay_nets.py <netlist.v> <nets.tsv> [--long 200] [--mems mems.tsv]: which paths of the block the long wires belong to (K60-297)

nets.tsv: name, width, height of each net's box (um) from the placed block. A flat netlist has lost the words, so every net is told by what it lies between: the registers, memories and ports
it can come from and those it can go to, found through the gates (sets carried along in topological order). Data sources and control are kept apart: a net is
"control" when no data register, memory output or data port feeds it."""
import collections
import re
import sys

args = sys.argv[1:]; opt = lambda k, d: args[args.index(k) + 1] if k in args else d
LONG = float(opt('--long', 200)); memk = {}
for l in open(opt('--mems', '/dev/null')):
    c = l.rstrip().split('\t')
    if len(c) > 3: memk[c[1]] = re.sub(r'\[\d+\].*', '', c[3])
text = open(args[0]).read(); clean = lambda s: re.sub(r'[\\\s]', '', s)
CTL = re.compile(r'^(state|busy|done|col|fcnt|ri|rd_v|ld_v|st_v|fin|last_rd|l_|w$|rrows|rect|row_cls|col_cls|rd_rot|rd_hi|rd_idx|rs_rot|rs_flat|rs_part|rs_c4|res_off_r|res_flip_r|res_tw_r|wr_s|wr_b|wr_col|wr_flat|wr_all|wr_one|vflat|nzr|dc_multi|ld_i|st_i|g_uq|cv|port )')


def group(n):
    n = clean(n); n = re.sub(r'\[\d+\]$', '', n); n = re.sub(r'\[\d+\]', '', n)
    if n.startswith('g_unr'): return 'u_unr'
    return n


drv = {}; cells = []; seq = {}; src = collections.defaultdict(set); dst = collections.defaultdict(set)
ports = {clean(m[2]): m[1] for m in re.finditer(r'^ (input|output) (?:\[\d+:\d+\] )?(\S+);', text, re.M)}
for m in re.finditer(r'^ ([A-Za-z]\w*) (\\\S+ |\w+) \((.*?)\);', text, re.S | re.M):
    k, name, body = m[1], clean(m[2]), m[3]
    if k in ('module', 'input', 'output', 'wire'): continue
    pins = []
    for p in re.finditer(r'\.\\?([\w\[\]]+)\s*\(\s*(\{.*?\}|[^(){}]*?)\s*\)', body, re.S):
        v = p[2]; pins += [(p[1], clean(x)) for x in (v[1:-1].split(',') if v.startswith('{') else [v]) if x.strip()]
    if k.startswith('csram'):
        g = memk.get(k, k)
        for p, n in pins:
            p = re.sub(r'\[\d+\]$', '', p)
            if '_CLK' in p: continue
            (src if p.endswith('_Q') else dst)[n].add(f"{g} {'read' if p.endswith('_Q') else 'write' if p.endswith('_D') else 'enable' if p.startswith('W') and p.endswith('_EN') else 'address'}")
    elif k.startswith('DFF'):
        q = dict(pins); g = group(q.get('Q', q.get('QN', name)))
        for p in ('Q', 'QN'):
            if p in q: src[q[p]].add(g); seq[q[p]] = g
        dst[q['D']].add(g)
    elif k.startswith('CLKGATE'):
        q = dict(pins); dst[q['E']].add('clock enable')
    elif k.startswith(('LOGIC', 'FILL', 'TAP', 'ANTENNA')): continue
    else:
        o = [n for p, n in pins if p in ('Z', 'ZN', 'CO', 'S') and not (k.startswith('MUX') and p == 'S')]; i = [n for p, n in pins if (p, n) not in [(p2, n2) for p2, n2 in pins if n2 in o]]
        cells.append((o, i))
for n, d in ports.items(): pass
allp = lambda n: ports.get(re.sub(r'\[\d+\]$', '', n))
byin = collections.defaultdict(list); need = []; made = {}
for c, (o, i) in enumerate(cells):
    for n in o: made[n] = c
for c, (o, i) in enumerate(cells):
    need.append(sum(n in made for n in i))
    for n in i: byin[n].append(c)
nets = set(made) | set(byin) | set(src) | set(dst)
for n in nets:
    d = allp(n)
    if d == 'input': src[n].add('port ' + group(n))
    if d == 'output': dst[n].add('port ' + group(n))
order = [c for c in range(len(cells)) if not need[c]]
for c in order:
    for n in cells[c][0]:
        for r in byin[n]:
            need[r] -= 1
            if not need[r]: order.append(r)
print(f'{len(cells)} gates, {len(order)} in order')
S = {n: frozenset(v) for n, v in src.items()}; memo = {}
un = lambda sets: memo.setdefault(k, frozenset().union(*k)) if (k := frozenset(sets)) not in memo else memo[k]
for c in order:
    o, i = cells[c]; s = un(S.get(n, frozenset()) for n in i)
    for n in o: S[n] = s
D = {n: frozenset(v) for n, v in dst.items()}
for c in reversed(order):
    o, i = cells[c]; s = un(D.get(n, frozenset()) for n in o)
    for n in i: D[n] = un([D.get(n, frozenset()), s])
tab = collections.defaultdict(lambda: [0, 0, 0.0, 0.0]); tot = 0
show = lambda s: ' + '.join(sorted(s)[:4]) + (f' + {len(s) - 4} more' if len(s) > 4 else '')
for l in open(args[1]):
    r = l.rstrip('\n').split('\t'); n = clean(r[0]); x, y = float(r[1]), float(r[2])
    if x + y < LONG: continue
    s, d = S.get(n, frozenset()), D.get(n, frozenset()); data = {g for g in s if not CTL.match(g)}; tot += x + y
    k = ('clock' if n.startswith('clk') else 'control: ' + show(s) if not data else show(data), show({g for g in d}))
    t = tab[k]; t[0] += 1; t[2] += x; t[3] += y
def NAME(a, b):       # itx2d's functions; another block shows as 'other'
    w, u = 'write' in b, 'u_unr' in a
    if a == 'clock': return 'clock tree'
    if w and ('wr_lo' in a or 'wr_hi' in a): return 'write rotators -> ' + ('both memories' if 'g_bank w' in b and 'g_res w' in b else 'transpose banks' if 'g_bank' in b else 'residual store')
    if ('tm_waddr' in a or a.startswith('control')) and ('write' in b or 'enable' in b and 'clock' not in b or 'address' in b): return 'write and read addresses, enables, turn of the write rotators'
    if 'g_bank read' in a or 'ld_row' in b: return 'bank read rotator, zero bits, pre-scale -> engine input' + (' (its control)' if a.startswith('control') else '')
    if u and 'u_unr' in b: return 'inside the unrolled engine'
    if 'wr_lo' in b or 'wr_hi' in b: return 'store: rounding, clamp, select -> write register' + (' (its control)' if a.startswith('control') else '')
    if 'res_data16' in b: return 'residual read rotator -> port'
    return 'other'


print(f'nets over {LONG:.0f} um: {sum(t[0] for t in tab.values())}, {tot / 1e6:.2f} m')
part = collections.defaultdict(lambda: [0, 0, 0.0, 0.0])
for (a, b), t in tab.items():
    q = part[NAME(a, b)]
    for z in range(4): q[z] += t[z]
print('by function:')
for a, t in sorted(part.items(), key=lambda q: -q[1][2] - q[1][3]): print(f'{(t[2] + t[3]) / 1e6:6.3f} m {t[0]:6} nets  across {t[2] / 1e6:.2f} up {t[3] / 1e6:.2f} | {a}')
print('in detail:')
for (a, b), t in sorted(tab.items(), key=lambda q: -q[1][2] - q[1][3])[:45]:
    print(f'{(t[2] + t[3]) / 1e6:6.3f} m {t[0]:6} nets  across {t[2] / 1e6:.2f} up {t[3] / 1e6:.2f} | {a}  ->  {b}')
