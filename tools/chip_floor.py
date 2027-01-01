#!/usr/bin/env python3
"""chip_floor.py <command> [--state now|<a state of changes.tsv>] [--floor synth/chip/floor] ...

The decoder's cut list and floorplan from tables (docs/chip-floorplan.md, K60-236). Every number comes from the files in
synth/chip/floor/, so a change there and one run redoes the tables, the drawing and the coordinates:
    units.tsv      what the units are (tools/chip_cut_wires.py's input)
    measured/      units.tsv, macros.tsv, bundles.tsv: that tool's output on a whole-decoder netlist; cross.tsv.gz: the slack of
                   every signal between units (bin/chip_cross.sh); chains.tsv: paths through several parts (tools/chip_cross_chains.py)
    cut.tsv        which units make a part, and whether the part is hardened, loose at the top, or a strip: cells of the top in the channel between two parts
    changes.tsv, logic.tsv    the memories and cells after the memory work, by state, with the source of each line
    needs.tsv      crossings whose logic changes: the clock they need
    params.tsv     utilisations, wire delay, target clocks: each with its source
    fixed.tsv      the parts that are finished blocks, with the outline they were laid out in
    tree-<state>.txt    the floorplan as a slicing tree: which parts share a side; sizes
                   follow from what each part needs (tools/chip_floor_shapes.py); name:c is a grid of a block's copies in c columns
Commands:
    cut            the cut list, summed against the netlist's own totals
    memories       the memories by part and array, bits, area
    wires          signals between parts, how many come out of logic and not a register, the clock they need without wires
    search [--moves N] [--seed S]    look for a tree with short wires (simulated annealing), write tree-<state>.txt
    plan           place the tree: table of parts and crossings; writes plan-<state>.svg, plan-<state>.tcl (OpenROAD), plan-<state>.tsv,
                   and the wire between every two units, plan-<state>-slow.tsv and -fast.tsv (for bin/chip_cross.sh)
    jobs           time and memory of each layout job, from the measured runs in measured/hard.tsv
    trial <dir>    black boxes of the plan's sizes with the plan's wires (LEF, verilog, tcl), to route the empty floorplan"""
import argparse
import collections
import gzip
import math
import os
import random
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'synth', 'chip'))
from sram_lib import ports, shape_model  # noqa: E402
sys.path.insert(0, os.path.join(ROOT, 'tools'))
import chip_floor_shapes as shapes  # noqa: E402
from chip_lay_macros import pins_of  # noqa: E402


def states(d):
    """'now' (the netlist as it is), then the states of changes.tsv in the order they stand there; each is applied over the one before"""
    return ['now'] + list(dict.fromkeys(r[0] for r in rows(os.path.join(d, 'changes.tsv'))))


NEAR = {'yg': 'rsy', 'uch': 'rsu', 'vch': 'rsv'}            # which plane of the row store a filter chain reads


def rows(path):
    op = gzip.open if path.endswith('.gz') else open
    return [l.rstrip('\n').split('\t') for l in op(path, 'rt') if l.strip() and l[0] != '#']


class Part:
    def __init__(s, name, kind, master, units, what):
        s.name, s.kind, s.master, s.units, s.what = name, kind, master, units, what
        s.cells, s.cell_um2, s.macros, s.bits, s.macro_um2, s.x, s.y, s.w, s.h = 0, 0.0, 0, 0, 0.0, 0, 0, 0, 0


class Floor:
    def __init__(f, d, state, split=False, copies=False, pairs=False, fewer=0):
        f.dir, f.state, f.name = d, state, state + ('-split' if split else '') + ('-pairs' if pairs else '')   # the names of tree and plan
        f.par = {r[0]: float(r[1]) for r in rows(os.path.join(d, 'params.tsv'))}
        f.states = states(d)
        if state not in f.states:
            sys.exit(f'--state: {state} is none of {f.states}')
        on = f.states[:f.states.index(state) + 1]
        m = os.path.join(d, 'measured')
        f.units = {r[0]: (int(r[1]), float(r[3]), int(r[4]), int(r[5]), int(r[6]), int(r[7])) for r in rows(os.path.join(m, 'units.tsv'))[1:]}
        f.total = f.units.pop('total')
        f.has_fb0 = f.units.get('fb0', (0,))[0] > 0           # a netlist from before the row store answered reconstruction (32dbc94)
        f.cells = {u: [v[0], v[1]] for u, v in f.units.items()}
        f.mem = collections.defaultdict(list)               # unit -> [key, width, depth, count, ports]
        for r in rows(os.path.join(m, 'macros.tsv'))[1:]:
            f.mem[r[0]].append([f'{r[2]}:{r[3]}:{r[4]}x{r[5]}', int(r[4]), int(r[5]), 1, 1 if r[8:9] == ['1'] else r[7].count('R') + r[7].count('W')])
        f.outlines = collections.defaultdict(list)           # unit -> its memories' outlines (of the netlist: a state's changes are areas only)
        for r in rows(os.path.join(m, 'macros.tsv'))[1:]:
            one = r[8:9] == ['1']; f.outlines[r[0]].append(shapes.outline(shape_model(int(r[4]), int(r[5]), 'R' if one else r[7], f.par['array_ns_per_mm'])[2], len(pins_of(ports(r[7]))[1])))
        f.fixed = shapes.fixed(d, os.path.join(ROOT, 'synth', 'chip', 'lay'))
        for st in on[1:]:
            ch = [r for r in rows(os.path.join(d, 'changes.tsv')) if r[0] == st]
            for u in {u for r in ch for u in r[1].split(',')}:
                old, new, hit = f.mem[u], [], set()
                mine = [r for r in ch if u in r[1].split(',')]
                keep = []
                for e in old:
                    k = [i for i, r in enumerate(mine) if r[2] != '+' and re.fullmatch(r[2], e[0])]
                    hit |= set(k)
                    if not k:
                        keep.append(e)
                for i, r in enumerate(mine):
                    if r[2] == '+':
                        hit.add(i)
                    if i not in hit:
                        sys.exit(f'changes.tsv: {st} {u}: nothing matches {r[2]}')
                    w, dp, n, p = map(int, r[3:7])
                    if n:
                        name = r[2] if r[2] == '+' else next(e[0] for e in old if re.fullmatch(r[2], e[0])).rsplit(':', 1)[0]
                        new.append([f'{name}:{w}x{dp}', w, dp, n, p])
                f.mem[u] = keep + new
                if len(keep) < len(old) or new:              # its memories' outlines anew, for the check whether they fit
                    f.outlines[u] = []
                    for k, w, dp, c, np in f.mem[u]:
                        q = ' '.join(f'{d}{math.ceil(math.log2(dp))}x{w}' for d in ['sR'] * (np - np // 2) + ['W'] * (np // 2))
                        f.outlines[u] += [shapes.outline(f.macro(w, dp, np), len(pins_of(ports(q))[1]))] * c
            for r in rows(os.path.join(d, 'logic.tsv')):
                if r[0] == st:
                    f.cells[r[1]][0] += int(r[2]); f.cells[r[1]][1] += float(r[3])
        f.parts, f.of, f.shapes = {}, {}, {}
        for n, kind, master, us, what in rows(os.path.join(d, 'cut.tsv')):
            p = Part(n, 'loose' if kind == 'strip' else kind, master, us.split(','), what)
            p.between = master.split('+') if kind == 'strip' else None
            for u in p.units:
                if u in f.of:
                    sys.exit(f'cut.tsv: unit {u} is in {f.of[u]} and in {n}')
                f.of[u] = n
                p.cells += f.cells[u][0]; p.cell_um2 += f.cells[u][1]
                for k, w, dp, c, np in f.mem[u]:
                    p.macros += c; p.bits += c * w * dp; p.macro_um2 += c * f.macro(w, dp, np)
            if p.cells or p.macros:
                f.parts[n] = p
        miss = set(f.units) - set(f.of)
        if miss:
            sys.exit(f'cut.tsv: units in no part: {sorted(miss)}')
        f.arrays = collections.defaultdict(list)             # copies of one layout must have one outline: they are placed as a grid
        for p in f.parts.values():
            if p.between:
                continue
            f.arrays[p.master if p.master != '-' and p.kind == 'hard' else p.name].append(p.name)
        f.arrays = {v[0].rstrip('0123456789') if len(v) > 1 else v[0]: v for v in f.arrays.values()}
        if pairs:                                            # the tile engines as two stacks of two, which the tree may put apart
            v = f.arrays.pop('ts'); f.arrays.update({'tsl': v[:2], 'tsr': v[2:]})
        f.bundles = []
        bus = set()
        for n, a, reg, to in rows(os.path.join(m, 'bundles.tsv'))[1:]:
            to = to.split(',')
            if copies and a == 'host' and int(reg) and 'die' not in to:   # request 5: every part keeps its own copy of the frame registers
                bus |= {f.of.get(u, u) for u in to} - {'hst', 'fb0'}
                continue
            if f.has_fb0 and state != 'now':
                a, to = f.no_fb0(a, to)
            a = f.of.get(a, a); t = {f.of.get(u, u) for u in to} - {a}
            if a != 'die' and a not in f.parts:
                continue
            t = sorted(x for x in t if x == 'die' or x in f.parts)
            if t:
                f.bundles.append((int(n), a, int(reg), t))
        for p in f.parts.values():
            p.area = p.cell_um2 * f.par['cell_growth'] / f.par['cell_util'] + p.macro_um2 / f.par['macro_util']

        if split:
            f.split_rs()
        # fewer wires (docs/chip-floorplan.md, section 7): 1 = a CDF row, 246 bits, in four clocks of 62, to the engines and back; 2 = and the
        # block record, 637, in two of 319. Bundles are counts without names: the wires leave the bundles they are known to be in
        cut = [('hst', 'ts0,ts1,ts2,ts3', 184), ('teg', 'hst', 184)] + [(f'ts{e}', 'teg', 184 + (318 if fewer > 1 else 0)) for e in range(4)] if fewer else []
        for a, to, k in cut:
            for i, (n, d_, reg, t) in enumerate(f.bundles):
                if k and d_ == a and ','.join(t) == to:
                    m = min(k, n); k -= m; f.bundles[i] = (n - m, d_, reg, t)
            if k:
                sys.exit(f'--fewer: {k} wires of {a} to {to} not found')
        if copies:                                           # written over one bus: 32 bits of data, 4 enables, 10 of address, 1
            f.bundles.append((47, 'hst', 1, sorted(bus)))
        master = collections.defaultdict(list)               # and one size: the largest copy's
        for v in f.arrays.values():
            master[f.parts[v[0]].master if f.parts[v[0]].kind == 'hard' else v[0]] += v
        for v in master.values():
            m = max(f.parts[n].area for n in v)
            for n in v:
                f.parts[n].area = m

    @staticmethod
    def no_fb0(a, to):
        """a signal once fb0 is gone (docs/no-fb0.md): the row store answers reconstruction's reads, so it takes the read request.
        fb0's writes go (the row store has its own already), and so does the host's read of it"""
        if a == 'fb0':
            return 'rs', [u for u in to if u != 'top']
        return a, ['rs' if u == 'fb0' else u for u in to if u != 'fb0' or a == 'rc']

    def macro(f, w, d, np):
        return shape_model(w, d, 'R' * (np - np // 2) + 'W' * (np // 2), f.par['array_ns_per_mm'])[2]

    def near(f, a, b):
        """the pairs a crossing (a, b) of the netlist belongs to: itself, or with a split row store one or three"""
        if 'rsy' not in f.parts or 'rs' not in (a, b):
            return [(a, b)]
        o = b if a == 'rs' else a
        return [(q, b) if a == 'rs' else (a, q) for q in ([NEAR[o]] if o in NEAR else ['rsy', 'rsu', 'rsv'])]

    def split_rs(f):
        """the row store as three blocks, one a plane, each beside its filter chain: the RTL request of docs/chip-floorplan.md"""
        old = f.parts.pop('rs'); f.arrays.pop('rs')
        near = NEAR
        for n, ch in (('rsy', 0), ('rsu', 1), ('rsv', 1)):
            p = f.parts[n] = Part(n, 'hard', 'fc_rstore plane', ['rs'], f'row store, plane {n[2]}')
            p.cells, p.cell_um2 = old.cells // 3, old.cell_um2 / 3
            for k, w, dp, c, np in f.mem['rs']:
                if (dp == max(e[2] for e in f.mem['rs'])) == (ch == 0):   # luma's memories are the deep ones
                    c //= 1 + ch
                    p.macros += c; p.bits += c * w * dp; p.macro_um2 += c * f.macro(w, dp, np)
            p.area = p.cell_um2 * f.par['cell_growth'] / f.par['cell_util'] + p.macro_um2 / f.par['macro_util']
        f.arrays.update({'rsy': ['rsy'], 'rsu': ['rsu', 'rsv']})
        new = []
        for n, a, reg, t in f.bundles:
            if a == 'rs':
                for q in {near.get(x) for x in t}:
                    if q:
                        new.append((n, q, reg, [x for x in t if near.get(x) == q]))
                far = [x for x in t if x not in near]
                if far:
                    new += [(n, q, reg, far) for q in ('rsy', 'rsu', 'rsv')]
            else:
                new.append((n, a, reg, [y for x in t for y in (('rsy', 'rsu', 'rsv') if x == 'rs' else (x,))]))
        f.bundles = new

    def pairs(f):
        """(from, to) -> [signals, out of logic, static]"""
        out = collections.defaultdict(lambda: [0, 0])
        for n, a, reg, to in f.bundles:
            for t in to:
                out[a, t][0] += n; out[a, t][1] += n * (not reg)
        return out

    def needs(f):
        """(from, to) -> sorted needed ns of the signals, no wires"""
        p = os.path.join(f.dir, 'measured', 'cross.tsv.gz')
        out = collections.defaultdict(list)
        if os.path.exists(p):
            for a, b, sig, s in rows(p):
                if f.has_fb0 and f.state != 'now' and s != 'none':
                    if b == 'fb0' or (a, b) == ('fb0', 'top'):
                        continue                                  # its input side was fb0's own address logic, on the memory's second clock (gone, K60-284)
                    a = 'rs' if a == 'fb0' else a
                    if (a, b) == ('rc', 'el') and re.match(r'u_dec\.fb_(re|r16|plane|x|y)\b', sig):
                        for q in f.near('rcg', 'rs'):             # the read request: the row store registers it as edge_line's memories do
                            out[q].append(1.0 - float(s))
                a, b = f.of.get(a, a), f.of.get(b, b)
                if a != b and s != 'none':
                    for q in f.near(a, b):
                        out[q].append(1.0 - float(s))
        for st, a, b, n, ns, src in rows(os.path.join(f.dir, 'needs.tsv')):
            if f.states.index(st) <= f.states.index(f.state):
                for q in f.near(a, b):
                    out[q] = sorted(out[q], reverse=True)[int(n):] + [float(ns)] * int(n)
        return {k: sorted(v, reverse=True) for k, v in out.items()}

    # ---------------------------------------------------------------- the tree
    def read_tree(f):
        t = re.findall(r'[()]|[\w:]+', open(os.path.join(f.dir, f'tree-{f.name}.txt')).read())

        def node(i):
            if t[i] != '(':
                return t[i], i + 1
            op = t[i + 1]; a, i = node(i + 2); b, i = node(i)
            return [op, a, b], i + 1
        r = node(0)[0]
        if sorted(x.split(':')[0] for x in leaves(r)) != sorted(f.arrays):
            sys.exit(f'tree-{f.name}.txt: {sorted(set(x.split(":")[0] for x in leaves(r)) ^ set(f.arrays))} differ from the cut')
        return r

    def shape(f, step):
        """the parts' shapes at this step of widths, um"""
        if step not in f.shapes:
            what = {n: (p.area, [m for u in p.units for m in f.outlines[u]], f.fixed.get(p.master) if p.kind == 'hard' else None) for n, p in f.parts.items()}
            f.shapes[step] = shapes.Shapes(what, f.arrays, f.par['channel_um'], step)
        return f.shapes[step]

    def layout(f, tree, step=40):
        """part -> its outline without the channel, the die without its ring; None when nothing fits"""
        r = f.shape(step).place(tree)
        if r is None:
            return None
        box, side = r; g = f.par['channel_um']; out = {}
        for n, (x, y, w, h) in box.items():
            q = f.shape(step).parts[n][2]
            out[n] = (x + (w - q[0]) / 2, y + (h - q[1]) / 2, *q) if q else (x + g / 2, y + g / 2, w - g, h - g)       # a finished block in the middle of its place
        for n, p in f.parts.items():                          # a strip: the middle of the channel between its two parts, strip_um high, as long as they stand face to face
            if p.between:
                a, b = (out[q] for q in p.between); t = f.par['strip_um']
                lap = [max(a[k], b[k]) for k in (0, 1)]; end = [min(a[k] + a[k + 2], b[k] + b[k + 2]) for k in (0, 1)]; k = 0 if end[0] - lap[0] > end[1] - lap[1] else 1
                mid = (lap[1 - k] + end[1 - k]) / 2; v = [0, 0, 0, 0]; v[k], v[k + 2], v[1 - k], v[3 - k] = lap[k], end[k] - lap[k], mid - t / 2, t; out[n] = tuple(v)
                p.stray = lap[1 - k] - end[1 - k] > 1.5 * g or min(v[2:]) <= 0 or v[k + 2] * t < p.area         # not neighbours: no channel to stand in
        return out, side, side

    def misfits(f, box):
        """what is wrong with these outlines (part -> x, y, w, h): too small, too narrow for the memories, another outline than the finished block's, over each other"""
        out = []; l = [(n, b) for n, b in box.items() if n in f.parts]
        for n in f.parts:
            if n not in box: out.append(f'{n}: not in the plan')
        for n, (x, y, w, h) in l:
            need, macros, fix = f.shape(40).parts[n]
            why = (f'{w} x {h} um, laid out in {fix[0]} x {fix[1]}' if max(abs(w - fix[0]), abs(h - fix[1])) > 0.2 else None) if fix else shapes.fits(w + 0.2, h + 1.5, need, macros)        # as much as the snap to sites and rows takes
            if why: out.append(f'{n}: {why}')
        for i, (n, a) in enumerate(l):
            out += [f'{n} lies over {m}' for m, b in l[i + 1:] if min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]) > 1 and min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]) > 1]
        return out

    def reach(f, a, b, box, W, H):
        """um between part a and part b (or the die's edge): the gap between the outlines, and for a loose part or an array of
        memories the way inside (params.tsv: inside_*, a share of its half perimeter)"""
        def inside(n):
            p = f.parts[n]
            if any(f.parts[q].between and o in f.parts[q].between for q, o in ((a, b), (b, a)) if q in f.parts):          # a strip and its neighbour: straight across the channel
                return 0.0
            k = 'inside_loose' if p.kind == 'loose' else 'inside_array' if p.macro_um2 > 0.8 * (p.macro_um2 + p.cell_um2) else 'inside_hard'
            return f.par[k] * (box[n][2] + box[n][3])
        if a == 'die':
            a, b = b, a
        x, y, w, h = box[a]
        if b == 'die':
            return min(x, y, W - x - w, H - y - h) + inside(a)
        u, v, s, t = box[b]
        return max(0.0, u - x - w, x - u - s) + max(0.0, v - y - h, y - v - t) + inside(a) + inside(b)

    def cost(f, tree):
        r = f.layout(tree)
        if r is None:
            return math.inf
        box, W, H = r; c = 0.0
        for (a, b), (n, comb) in f.weight.items():
            um = f.reach(a, b, box, W, H)
            c += (n + f.par['comb_weight'] * comb) * um
            if (a, b) in f.worst:                             # and a crossing over the first target costs, by how much it is over
                c += f.par['late_weight'] * max(0.0, f.worst[a, b] + um / 1000 * f.par['ns_per_mm'] * f.par['detour'] + f.par['skew_ns'] - f.par['clock_ns'])
        for need, ch in f.chains:                             # and so does a path through several parts, over all its wires
            um = sum(f.reach(a, b, box, W, H) for a, b in zip(ch, ch[1:]))
            c += f.par['late_weight'] * max(0.0, need + um / 1000 * f.par['ns_per_mm'] * f.par['detour'] + f.par['skew_ns'] - f.par['clock_ns'])
        for x, y, w, h in box.values():
            r = max(w / h, h / w)
            if r > f.par['aspect_max']:
                c *= 1 + 0.5 * (r - f.par['aspect_max'])
        c *= 2 ** sum(bool(p.between and p.stray) for p in f.parts.values())
        return c * (W * H / f.shape(40).ideal) ** f.par['die_weight']

    def search(f, moves, seed, near=False):
        rnd = random.Random(seed)
        f.weight = {k: (n * (f.par['static_weight'] if k[0] == 'hst' else 1), c * (f.par['static_weight'] if k[0] == 'hst' else 1)) for k, (n, c) in f.pairs().items()}
        f.worst = {k: v[0] for k, v in f.needs().items()}
        p = os.path.join(f.dir, 'measured', 'chains.tsv')
        f.chains = [(float(r[0]), r[1].split()) for r in rows(p)] if os.path.exists(p) else []
        ls = [k if len(v) == 1 else f'{k}:1' for k, v in f.arrays.items()]; rnd.shuffle(ls)
        while len(ls) > 1:
            a, b = ls.pop(0), ls.pop(0); ls.append([rnd.choice('HV'), a, b])
        best = cur = f.read_tree() if near else ls[0]; bc = cc = f.cost(cur)
        for i in range(moves):
            t = cc * (0.02 if near else 0.08) * (2e-3 ** (i / moves)); new = move(cur, rnd, f.arrays); c = f.cost(new)
            if c < cc or rnd.random() < math.exp((cc - c) / t):
                cur, cc = new, c
                if c < bc:
                    best, bc = new, c
        return best, bc


def leaves(t):
    return [t] if isinstance(t, str) else leaves(t[1]) + leaves(t[2])


def text(t):
    return t if isinstance(t, str) else f'({t[0]} {text(t[1])} {text(t[2])})'


def copy(t):
    return t if isinstance(t, str) else [t[0], copy(t[1]), copy(t[2])]


def move(t, rnd, arrays):
    t = copy(t); inner, slots = [], []

    def walk(n):
        inner.append(n)
        for i in (1, 2):
            slots.append((n, i))
            if not isinstance(n[i], str):
                walk(n[i])
    walk(t)
    k = rnd.random()
    grids = [(n, i) for n, i in slots if isinstance(n[i], str) and ':' in n[i]]
    if k < 0.06 and grids:                                    # another number of columns for a grid of copies
        n, i = rnd.choice(grids); q = n[i].split(':')[0]; m = len(arrays[q])
        n[i] = f'{q}:{rnd.choice([c for c in range(1, m + 1) if m % c == 0])}'
    elif k < 0.2:
        n = rnd.choice(inner); n[0] = 'V' if n[0] == 'H' else 'H'
    elif k < 0.3:
        n = rnd.choice(inner); n[1], n[2] = n[2], n[1]
    elif k < 0.7:                                             # two sub-trees, neither inside the other, change places
        (a, i), (b, j) = rnd.sample(slots, 2)
        if set(leaves(a[i])).isdisjoint(leaves(b[j])):
            a[i], b[j] = b[j], a[i]
    else:                                                     # a sub-tree goes beside another
        (a, i) = rnd.choice(slots)
        m, rest = a[i], a[3 - i]
        away = [(b, j) for b, j in slots if b is not a and set(leaves(b[j])).isdisjoint(leaves(m)) and b[j] is not a]
        if away and a is not t:
            (b, j) = rnd.choice(away)
            up = next((n, q) for n, q in slots if n[q] is a)
            if not set(leaves(b[j])) & set(leaves(a)):
                b[j] = [rnd.choice('HV'), b[j], m] if rnd.random() < 0.5 else [rnd.choice('HV'), m, b[j]]
                up[0][up[1]] = rest
    return t


# -------------------------------------------------------------------- what is printed and written
def cmd_cut(f, a):
    print(f'state {f.state}\n\n| part | kind | module | cells | cell area mm2 | macros | Mbit | macro area mm2 | outline mm2 | what |\n|---|---|---|---:|---:|---:|---:|---:|---:|---|')
    s = [0] * 6
    for p in f.parts.values():
        v = (p.cells, p.cell_um2 / 1e6, p.macros, p.bits / 1e6, p.macro_um2 / 1e6, p.area / 1e6)
        s = [x + y for x, y in zip(s, v)]
        print(f'| {p.name} | {p.kind} | {p.master} | {v[0]:,} | {v[1]:.3f} | {v[2]} | {v[3]:.2f} | {v[4]:.2f} | {v[5]:.2f} | {p.what} |')
    print(f'| **sum** | | | {s[0]:,} | {s[1]:.3f} | {s[2]} | {s[3]:.2f} | {s[4]:.2f} | {s[5]:.2f} | |')
    loose = sum(p.cells for p in f.parts.values() if p.kind == 'loose')
    print(f'\nloose at the top: {loose:,} cells, {sum(p.macros for p in f.parts.values() if p.kind == "loose")} macros; largest part {max(p.cells for p in f.parts.values()):,} cells')
    if f.state == 'now':
        t = f.total
        ok = s[0] == t[0] and s[2] == t[2] + t[4] and round(s[3] * 1e6) == t[3] + t[5]
        print(f'the netlist: {t[0]:,} cells, {t[2] + t[4]} macros, {(t[3] + t[5]) / 1e6:.2f} Mbit: ' + ('the same' if ok else 'DIFFERENT'))
        if not ok:
            sys.exit(1)


def cmd_memories(f, a):
    print('| part | unit | array | width x depth | count | ports | Mbit | mm2 |\n|---|---|---|---|---:|---:|---:|---:|')
    tot = [0, 0.0, 0]
    for p in f.parts.values():
        for u in p.units:
            g = collections.Counter()
            for k, w, d, c, np in f.mem[u]:
                g[re.sub(r'\[\d+\]|\$\S*(?=:)', '*', k).rsplit(':', 1)[0], w, d, np] += c
            for (k, w, d, np), c in sorted(g.items(), key=lambda x: -x[0][1] * x[0][2] * x[1]):
                b, m = c * w * d, c * f.macro(w, d, np)
                tot[0] += b; tot[1] += m; tot[2] += c
                print(f'| {p.name} | {u} | {k} | {w} x {d} | {c} | {np} | {b / 1e6:.3f} | {m / 1e6:.3f} |')
    print(f'| **sum** | | | | {tot[2]} | | {tot[0] / 1e6:.2f} | {tot[1] / 1e6:.2f} |')


def crossings(f):
    need, out = f.needs(), []
    for (a, b), (n, comb) in sorted(f.pairs().items(), key=lambda k: -k[1][0]):
        v = need.get((a, b), [])
        out.append((a, b, n, comb, v))
    return out


def cmd_wires(f, a):
    print('| from | to | signals | out of logic | need, worst ns | need, median ns |\n|---|---|---:|---:|---:|---:|')
    for x, y, n, comb, v in crossings(f):
        if n >= a.least:
            print(f'| {x} | {y} | {n} | {comb} | ' + (f'{v[0]:.3f} | {v[len(v) // 2]:.3f} |' if v else '- | - |'))


def cmd_search(f, a):
    best = min((f.search(a.moves, a.seed + k, a.near) for k in range(a.starts)), key=lambda r: r[1])
    p = os.path.join(f.dir, f'tree-{f.name}.txt')
    open(p, 'w').write(text(best[0]) + '\n')
    print(f'{p}: weighted wire {best[1] / 1e6:.1f} m: {text(best[0])}')


def cmd_plan(f, a):
    r = f.layout(f.read_tree(), 5)
    if r is None:
        sys.exit(f'tree-{f.name}.txt: its parts fit in no die up to {f.shape(5).n * 5 / 1000:.1f} mm')
    if any(p.between and p.stray for p in f.parts.values()):
        sys.exit(f'tree-{f.name}.txt: a strip has no channel between its two parts')
    box, W, H = r; P, snap = f.par, lambda v, g: round(round(v / g) * g, 3)
    gap, edge = P['channel_um'], P['edge_um']; die = W + 2 * edge
    print(f'state {f.state}: die {die / 1000:.2f} x {die / 1000:.2f} mm = {die * die / 1e6:.1f} mm2; parts {sum(p.area for p in f.parts.values()) / 1e6:.1f} mm2, '
          f'memories {sum(p.macro_um2 for p in f.parts.values()) / 1e6:.1f}, cells {sum(p.cell_um2 for p in f.parts.values()) / 1e6:.1f}, {sum(p.bits for p in f.parts.values()) / 1e6:.1f} Mbit\n')
    with open(os.path.join(f.dir, f'plan-{f.name}.tsv'), 'w') as o:
        o.write('part\tkind\tx_um\ty_um\tw_um\th_um\n')
        for n, (x, y, w, h) in box.items():
            f.parts[n].x, f.parts[n].y = snap(x + edge, 0.19), snap(y + edge, 1.4)
            f.parts[n].w, f.parts[n].h = snap(w, 0.19), snap(h, 1.4)
            q = f.parts[n]; o.write(f'{n}\t{q.kind}\t{q.x}\t{q.y}\t{q.w}\t{q.h}\n')
    bad = f.misfits({n: (p.x, p.y, p.w, p.h) for n, p in f.parts.items()})
    if bad:
        os.remove(os.path.join(f.dir, f'plan-{f.name}.tsv')); sys.exit('the plan does not hold its parts: ' + '; '.join(bad))
    q = list(f.parts.values())
    for i, a_ in enumerate(q):
        if min(a_.x, a_.y) < edge or max(a_.x + a_.w, a_.y + a_.h) > die - edge:
            sys.exit(f'{a_.name} is outside the core')
        for b_ in q[i + 1:]:
            if min(a_.x + a_.w, b_.x + b_.w) - max(a_.x, b_.x) > 0 and min(a_.y + a_.h, b_.y + b_.h) - max(a_.y, b_.y) > 0:
                sys.exit(f'{a_.name} and {b_.name} overlap')
    print('| part | x, y mm | w x h mm | shape |\n|---|---|---|---:|')
    for n, p in f.parts.items():
        print(f'| {n} | {p.x / 1000:.2f}, {p.y / 1000:.2f} | {p.w / 1000:.2f} x {p.h / 1000:.2f} | {max(p.w / p.h, p.h / p.w):.1f} |')
    skew = P['skew_ns']
    print(f"\nwire {P['ns_per_mm']} ns/mm around the blocks, {P['ns_per_mm_top']} over them, x {P['detour']} detour, {skew} ns skew and jitter; targets {P['clock_ns']} ns and {P['clock2_ns']} ns.\n"
          'Signals over a target are counted with the slow wire and, after the slash, with the fast one.\n')
    print('| from | to | signals | out of logic | mm | wire ns, slow / fast | need without wires ns | with the slow wire ns | over 1st target | over 2nd target | |\n|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|')
    metre = 0.0; cnt = [0] * 4
    for a_, b_, n, comb, v in crossings(f):
        mm = f.reach(a_, b_, box, W, H) / 1000; slow, fast = (mm * P[k] * P['detour'] for k in ('ns_per_mm', 'ns_per_mm_top'))
        metre += n * mm / 1000
        over = lambda ns, t: sum(x + ns + skew > t for x in v)
        o1, o2 = (over(slow, P['clock_ns']), over(fast, P['clock_ns'])), (over(slow, P['clock2_ns']), over(fast, P['clock2_ns']))
        cnt = [x + (y > 0) for x, y in zip(cnt, o1 + o2)]
        note = 'register' if o1[1] else 'register, or over the blocks' if o1[0] else 'for the 2nd target' if o2[1] else 'for the 2nd target, or over the blocks' if o2[0] else ''
        if n >= a.least or 'register' in note or o2[1]:
            print(f'| {a_} | {b_} | {n} | {comb} | {mm:.2f} | {slow:.2f} / {fast:.2f} | ' + (f'{v[0]:.2f} | {v[0] + slow + skew:.2f} | {o1[0]} / {o1[1]} | {o2[0]} / {o2[1]} | {note} |' if v else '- | - | - | - | |'))
    print(f"\npairs with a signal over the 1st target: {cnt[0]} with slow wires, {cnt[1]} with fast ones; over the 2nd: {cnt[2]} and {cnt[3]}")
    m = lambda *l: sum(P[f'tracks_{x}'] for x in l) * (die / 1000) ** 2 / 1000
    print(f"\ntop-level wire: {metre:.0f} m (each receiver its own wire); tracks over this die: metal7 and metal8 {m('m7', 'm8'):.0f} m, metal5 and metal6 {m('m5', 'm6'):.0f} m, most of the latter over hardened blocks")
    for k in ('ns_per_mm', 'ns_per_mm_top'):                 # for bin/chip_cross.sh: unit, unit, ns of the wire between their parts
        with open(os.path.join(f.dir, f'plan-{f.name}-{"slow" if k == "ns_per_mm" else "fast"}.tsv'), 'w') as o:
            for a_ in f.of:
                for b_ in f.of:
                    x, y = f.of[a_], f.of[b_]
                    if x != y and x in f.parts and y in f.parts:
                        o.write(f'{a_}\t{b_}\t{f.reach(x, y, box, W, H) / 1000 * P[k] * P["detour"]:.4f}\n')
    svg(f, box, W, H, die, edge)
    tcl(f, die, edge)


def cmd_jobs(f, a):
    m = [list(map(float, r[1:6])) + [r[0]] for r in rows(os.path.join(f.dir, 'measured', 'hard.tsv'))]
    grow = sorted(r[1] / r[0] for r in m)[len(m) // 2]
    sec, gb = max(r[2] / r[0] for r in m if r[0] > 5e4), max((r[3] - 1.0) / r[0] for r in m if r[0] > 5e4)   # the slowest and the largest a cell; the small ones are mostly start-up
    print(f'per netlist cell: x {grow:.2f} instances after layout (median of {len(m)} runs), at most {sec * 1000:.1f} s a thousand to the clock tree, 1 GB + {gb * 1e6:.1f} kB; '
          f'with global routing {f.par["route_kb"]:.0f} kB\n\n| layout | copies | cells | macros | hours to the clock tree | peak GB, clock tree | peak GB, global route | measured |\n|---|---:|---:|---:|---:|---:|---:|---|')
    tot = 0
    for k, v in f.arrays.items():
        p = f.parts[v[0]]
        if p.kind == 'hard':
            r = next((x for x in m if x[5] == p.name), None)
            h = (r[2] if r else sec * p.cells) / 3600; tot += h
            g = r[3] if r else 1 + gb * p.cells
            print(f'| {k} | {len(v)} | {p.cells:,} | {p.macros} | {h:.1f} | {g:.1f} | {1 + f.par["route_kb"] * p.cells * grow / 1e6:.1f} | {"yes" if r else "from the line above"} |')
    c = sum(p.cells for p in f.parts.values() if p.kind == 'loose')
    print(f'| top | 1 | {c:,} | {sum(p.macros for p in f.parts.values() if p.kind == "loose")} + {sum(p.kind == "hard" for p in f.parts.values())} blocks | {sec * c / 3600:.1f} | {1 + gb * c:.1f} | {1 + f.par["route_kb"] * c * grow / 1e6:.1f} | from the line above; the wires across the die are not in it |')
    print(f'\nsum of the hardened layouts one after the other: {tot:.1f} h')


def svg(f, box, W, H, die, edge):
    s = 1000 / die; col = {'loose': '#f2e3b3', 'hard': '#bcd4ea', 'array': '#c9dcc4'}
    o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1090" font-family="sans-serif"><rect width="1000" height="1090" fill="#fff"/>',
         f'<rect x="0.5" y="0.5" width="999" height="999" fill="#eee" stroke="#222"/>']
    for n, p in f.parts.items():
        c = col['loose' if p.kind == 'loose' else 'array' if p.macro_um2 > 0.8 * (p.macro_um2 + p.cell_um2) else 'hard']
        x, y, w, h = p.x * s, (die - p.y - p.h) * s, p.w * s, p.h * s
        o.append(f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" fill="{c}" stroke="#345"' + (' stroke-dasharray="6 4"' if p.kind == 'loose' else '') + f'><title>{n}: {p.what}</title></rect>')
        fs = max(9, min(24, w / 4.2, h / 3.2))
        for i, t in enumerate((n, f'{p.area / 1e6:.2f} mm2', f'{p.bits / 1e6:.1f} Mbit' if p.bits > 5e4 else f'{p.cells // 1000} k cells')):
            o.append(f'<text x="{x + w / 2:.1f}" y="{y + h / 2 + (i - 0.7) * fs * 1.1:.1f}" font-size="{fs if i == 0 else fs * 0.7:.1f}" text-anchor="middle" fill="#111">{t}</text>')
    top = sorted(((n, a, b) for (a, b), (n, c) in f.pairs().items() if 'die' not in (a, b) and a != 'hst'), reverse=True)[:24]
    for n, a, b in top:
        p, q = f.parts[a], f.parts[b]
        o.append(f'<line x1="{(p.x + p.w / 2) * s:.1f}" y1="{(die - p.y - p.h / 2) * s:.1f}" x2="{(q.x + q.w / 2) * s:.1f}" y2="{(die - q.y - q.h / 2) * s:.1f}" stroke="#b03020" stroke-opacity="0.45" stroke-width="{max(1, n / 180):.1f}"/>')
    e = f.par['clock_pin_at'] * 1000
    o.append(f'<path d="M {e:.0f} 999 l -9 -16 h 18 z" fill="#111"/><text x="{e + 14:.0f}" y="994" font-size="14">clk</text>')
    o.append(f'<text x="10" y="1030" font-size="18">state {f.state}: die {die / 1000:.2f} mm square. Blue: laid out by itself; green: mostly memory; yellow, dashed: cells of the top.</text>'
             f'<text x="10" y="1056" font-size="18">Red: the 24 widest bundles between parts, without the registers\' (hst). Assumptions: synth/chip/floor/params.tsv.</text></svg>')
    open(os.path.join(f.dir, f'plan-{f.name}.svg'), 'w').write('\n'.join(o) + '\n')


def tcl(f, die, edge):
    with open(os.path.join(f.dir, f'plan-{f.name}.tcl'), 'w') as o:
        o.write(f'# written by tools/chip_floor.py plan --state {f.state}: the top floorplan for OpenROAD (K60-236). Instances: part names.\n'
                f'initialize_floorplan -die_area {{0 0 {die:.2f} {die:.2f}}} -core_area {{{edge} {edge} {die - edge:.2f} {die - edge:.2f}}} -site FreePDK45_38x28_10R_NP_162NW_34O\nmake_tracks\n')
        o.write('proc put {n x y} { set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }\n')
        for n, p in f.parts.items():
            if p.kind == 'hard':
                o.write(f'put {n} {p.x} {p.y}   ;# {p.w} x {p.h}\n')
        o.write('# the loose parts: a guide each for the placer, lower left and upper right\n')
        for n, p in f.parts.items():
            if p.kind == 'loose':
                o.write(f'guide {n} {p.x} {p.y} {round(p.x + p.w, 3)} {round(p.y + p.h, 3)}\n')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('cmd', choices=['cut', 'memories', 'wires', 'search', 'plan', 'trial', 'jobs']); ap.add_argument('dir', nargs='?')
    ap.add_argument('--state', help='now, or a state of changes.tsv; default: the first of these'); ap.add_argument('--floor', default=os.path.join(ROOT, 'synth', 'chip', 'floor'))
    ap.add_argument('--near', action='store_true', help='search: start from the tree there is')
    ap.add_argument('--split-rs', action='store_true', help='the row store as a block a plane')
    ap.add_argument('--pairs', action='store_true', help='the tile engines in two stacks of two')
    ap.add_argument('--cut', help='trial: the signals by name, from this directory of tools/chip_cut_wires.py'); ap.add_argument('--late', help='trial: a table of bin/chip_cross.sh; signals below 0 stay on metal7 and 8')
    ap.add_argument('--copies', action='store_true', help='trial: the frame registers copied into each part, over one bus (request 5)')
    ap.add_argument('--fewer', type=int, default=0, choices=[0, 1, 2], help='trial: 1 CDF rows over 62 wires, 2 also the block record over 319')
    ap.add_argument('--least', type=int, default=30, help='pairs with fewer signals are left out of the tables')
    ap.add_argument('--moves', type=int, default=60000); ap.add_argument('--seed', type=int, default=1); ap.add_argument('--starts', type=int, default=4)
    a = ap.parse_args()
    f = Floor(a.floor, a.state or (states(a.floor) + ["now"])[1], a.split_rs, a.copies, a.pairs, a.fewer)
    if a.cmd == 'trial':
        from chip_floor_trial import trial
        cmd = lambda f, a: trial(f, a.dir, a.cut, a.late)
    else:
        cmd = globals()['cmd_' + a.cmd]
    cmd(f, a)


if __name__ == '__main__':
    main()
