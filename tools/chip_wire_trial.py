#!/usr/bin/env python3
"""chip_wire_trial.py plan <floor directory> <state> <cut directory> <crossings.tsv> <out directory>
chip_wire_trial.py report <floor directory> <state> <cut directory> <name> <crossings.tsv> <out directory>

A few crossings of the floorplan as real wires (K60-297): the parts of the plan as blocks nothing can stand in, the crossing's
signals from their pins on one part's edge to those on the other's, repeaters where cells can stand (the channels between
the parts and the loose parts), then OpenROAD's global and detailed route and the extraction (synth/chip/floor/wire.tcl, bin/chip_wire_trial.sh).

crossings.tsv: name, driving part, receiving part, a regular expression of signals; a line a crossing. A line "open <part>" makes a part
        that is an array of memories (the row store) a field of tiles of TILE um with gaps of GAP um where repeaters stand, and
        the wires of a crossing with "far" in a fifth column end at the tile farthest from their other end, not at the part's edge.
plan    writes trial.lef (the blocks), wires.v, wires.tcl (places), nets.tsv (crossing, net, signal, um, repeaters, ns by the model)
report  puts the measured delay of every signal into its path in place of the plan's: needs <cut>/<name>.tsv and <name>-wires.tsv, a run of
        bin/chip_cross.sh with the plan's wires and skew at the period wanted

Repeaters: the shortest way in time over a grid of 50 um of the places where a cell can stand, a stage timed as in tools/chip_wire.py
(library tables, wire as R and C a micron); metal5 and metal6 for stages up to 400 um, metal7 and metal8 above. A stage's slew stays under SLEW."""
import collections
import math
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_floor  # noqa: E402
import chip_floor_trial  # noqa: E402
import chip_wire  # noqa: E402

GRID, SLEW, SHORT = 50.0, 0.25, 400
TILE, GAP = 226.0, 24.0
CAP = {'BUF_X4': 242, 'BUF_X8': 484, 'BUF_X16': 968, 'BUF_X32': 1937}
SHARE = 8                                                     # repeaters (and ends in a field of memories) at one place: more, and the router finds no tracks between them


def rows(p):
    return [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and l[0] != '#']


def stages(lib):
    """length in steps of 25 um -> (ns, buffer, layers): the quickest stage of that length whose slew is fine"""
    bufs, out = chip_wire.tables(lib), {}
    for k in range(1, 241):
        L, best = k * 25, None
        for l in (('metal5',) if L <= SHORT else ('metal7',)):
            r, c = chip_wire.LAYERS[l]
            for b in ('BUF_X8', 'BUF_X16', 'BUF_X32'):
                if c * L + bufs[b][0] > CAP[b]:
                    continue
                d, s = chip_wire.chain(bufs[b], r, c, L)
                if s < SLEW and (best is None or d < best[0] - 0.002):
                    best = (d, b, l)
        if best:
            out[k] = best
    return out


def way(a, b, legal, st):
    """repeaters from a to b: [(x, y)], ns; legal: a list of places"""
    import numpy as np
    pts = np.array([a] + legal + [b]); n = len(pts); cost = np.full(max(st) + 2, np.inf)
    for k, v in st.items():
        cost[k] = v[0]
    dist, prev, done = np.full(n, np.inf), np.zeros(n, int), np.zeros(n, bool); dist[0] = 0.0
    while True:
        i = int(np.argmin(np.where(done, np.inf, dist)))
        if done[i] or dist[i] == np.inf:
            raise SystemExit(f'no way from {a} to {b}: every stage is longer than {max(st) * 25} um')
        if i == n - 1:
            break
        done[i] = True
        new = dist[i] + cost[np.clip(np.ceil(np.abs(pts - pts[i]).sum(1) / 25).astype(int), 1, max(st) + 1)]
        better = new < dist - 1e-9; dist[better] = new[better]; prev[better] = i
    p, i = [], prev[n - 1]
    while i:
        p.append((float(pts[i][0]), float(pts[i][1]))); i = prev[i]
    return p[::-1], float(dist[n - 1])

PINS = 16                                                     # wires that end on 50 um of a block's edge: metal7 (or 8) has 62 tracks there, 44 beside power and the router's reserve; packed one a row (1.4 um) it did not route, closer than this not tried


def apart(i):
    """the i-th cell at one place, um from its middle: two columns, rows 5.6 um apart. In neighbouring rows of 1.4 um they left thousands of shorts between their vias on metal7 (pitch 0.8 um)"""
    i %= SHARE; return (-6.0 if i % 2 else 6.0), (i // 2 - 1.5) * 5.6


def places(f, box, die, opens):
    """the blocks nothing can stand in, the tiles of the fields of memories, and where a repeater can stand"""
    edge = f.par['edge_um']; tiles = {}
    for q in opens:
        x, y, w, h = box[q]; nx, ny = int(w // (TILE + GAP)), int(h // (TILE + GAP))
        tiles[q] = [(x + (i + .5) * w / nx - TILE / 2, y + (j + .5) * h / ny - TILE / 2) for i in range(nx) for j in range(ny)]
    solid = {q: box[q] for q in box if f.parts[q].kind == 'hard' and q not in opens} | {f'{q}_{i}': (round(x, 2), round(y, 2), TILE, TILE) for q in opens for i, (x, y) in enumerate(tiles[q])}
    hard = list(solid.values())
    free = lambda x, y, e: not any(bx - e < x < bx + w + e and by - e < y < by + h + e for bx, by, w, h in hard)
    n = int((die - 2 * edge) / GRID)
    legal = [(edge + (i + .5) * GRID, edge + (j + .5) * GRID) for i in range(n) for j in range(n)]
    legal = [p for p in legal if free(*p, 20) and not any(box[q][0] < p[0] < box[q][0] + box[q][2] and box[q][1] < p[1] < box[q][1] + box[q][3] for q in opens)]
    legal += [(x + TILE + GAP / 2, y + TILE + GAP / 2) for q in opens for x, y in tiles[q]]        # the crossing of two gaps
    # the middle of a channel is not on the grid by itself: the sides of the blocks give their own lines
    for bx, by, w, h in [b for q, b in solid.items() if b[2] != TILE]:
        for t in [k * GRID for k in range(int(max(w, h) / GRID) + 2)]:
            legal += [p for p in ((bx - 50, by + t), (bx + w + 50, by + t)) if t <= h + 50 and free(*p, 20)] + [p for p in ((bx + t, by - 50), (bx + t, by + h + 50)) if t <= w + 50 and free(*p, 20)]
    legal = sorted({(round(x, 1), round(y, 1)) for x, y in legal if edge < x < die - edge - 10 and edge < y < die - edge - 10})
    strips = [box[q] for q, p in f.parts.items() if p.between]         # a strip is full of the top's registers: no repeaters in it
    legal = [p for p in legal if not any(x - 7 < p[0] < x + w + 7 and y - 10 < p[1] < y + h + 10 for x, y, w, h in strips)]
    return solid, tiles, legal


def lef(f, solid, path, pins={}):
    with open(path, 'w') as o:
        o.write('VERSION 5.7 ;\nBUSBITCHARS "[]" ;\nDIVIDERCHAR "/" ;\n')
        for q, (x, y, w, h) in solid.items():
            o.write(f'MACRO b_{q}\n  CLASS BLOCK ;\n  ORIGIN 0 0 ;\n  SIZE {w:.3f} BY {h:.3f} ;\n  SYMMETRY X Y ;\n' + pins.get(q, '') + '  OBS\n')
            for m in range(1, 5):
                o.write(f'    LAYER metal{m} ;\n      RECT 0.5 0.5 {w - .5:.3f} {h - .5:.3f} ;\n')
            if q not in f.parts:                              # a memory: its own wires end at metal4
                o.write(f'  END\nEND b_{q}\n'); continue
            k = math.sqrt(1 - f.par['m56_over_macros'] * f.parts[q].macro_um2 / f.parts[q].area)
            for m in (5, 6):
                o.write(f'    LAYER metal{m} ;\n      RECT {max(.5, w * (1 - k) / 2):.3f} {max(.5, h * (1 - k) / 2):.3f} {min(w - .5, w * (1 + k) / 2):.3f} {min(h - .5, h * (1 + k) / 2):.3f} ;\n')
            o.write(f'  END\nEND b_{q}\n')
        o.write('END LIBRARY\n')


def plan(floor, state, cut, sel, out):
    os.makedirs(out, exist_ok=True)
    f = chip_floor.Floor(floor, state); nets, name = {}, {}
    for i, (sig, a, pin, reg, to) in enumerate(rows(os.path.join(cut, 'nets.tsv'))):
        a = f.of.get(a, a); t = sorted({f.of.get(u, u) for u in to.split(',')} - {a})
        t = [x for x in t if x == 'die' or x in f.parts]
        if t and (a == 'die' or a in f.parts):
            nets[f'n{i}'] = [a] + t; name[f'n{i}'] = sig
    box, die, at, pins = chip_floor_trial.pins_of(f, nets, name, cut)
    edge = f.par['edge_um']; opens = [l.split()[1] for l in open(sel) if l.startswith('open')]; solid, tiles, legal = places(f, box, die, opens)
    st = stages(os.path.expanduser('~/chiplib/orfs/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib'))
    print('stage um -> ns: ' + ', '.join(f'{k * 25}: {st[k][0]:.3f} {st[k][1]}' for k in (4, 16, 20, 40, 80, 120, 160) if k in st) + f'; longest {max(st) * 25} um')
    put, v, wires, tab = [], [], [], []
    g = lambda x, p: round(round(x / p) * p, 3)
    memo = {}

    def outside(p):                                           # a cell just outside the edge the pin is on
        x, y, k = p; return {'L': (x - 6, y), 'R': (x + 6, y), 'B': (x, y - 4), 'T': (x, y + 4), 'A': (x, y)}[k]
    used, stand, ends, slot, moved = [collections.Counter() for _ in range(4)] + [[0.0]]

    def spread(p, q):                                         # the pin's place if 50 um of edge there still have room, else the nearest that have
        x, y, k = p; bx, by, w, h = box[q]; along = k in 'TB'; lo, n = (bx, w) if along else (by, h); v = x if along else y
        if k == 'A':                                          # a loose part, its pin anywhere inside: squares of 50 um
            cx, cy = int((x - bx) // GRID), int((y - by) // GRID); nx, ny = max(1, int(w // GRID)), max(1, int(h // GRID))
            i, j = min(((i, j) for i in range(nx) for j in range(ny) if slot[q, i, j] < PINS), key=lambda c: abs(c[0] - cx) + abs(c[1] - cy)); m = slot[q, i, j]; slot[q, i, j] += 1
            if (i, j) == (cx, cy): return p
            moved[0] = max(moved[0], (abs(i - cx) + abs(j - cy)) * GRID); return bx + (i + .5) * GRID, by + (j + (m + .5) / PINS) * GRID, k
        room = [i for i in range(max(1, int(n // GRID))) if slot[q, k, i] < PINS]
        if not room: raise SystemExit(f'{q}: more wires end on side {k} than its {n:.0f} um have tracks for')
        c = int((v - lo) // GRID); i = min(room, key=lambda i: abs(i - c)); m = slot[q, k, i]; slot[q, k, i] += 1; t = lo + (i + (m + .5) / PINS) * GRID
        moved[0] = max(moved[0], abs(t - v)); return (t, y, k) if along else (x, t, k)

    def end(n, q, other, far):                                     # where the wire of net n ends in part q
        if q not in opens or not far:
            return outside(spread(at[n][q], q))
        ox, oy = at[n][other][:2]; x, y = sorted(tiles[q], key=lambda t: -abs(t[0] - ox) - abs(t[1] - oy))[ends[q] // SHARE]; i = ends[q]; ends[q] += 1; return x + TILE / 2 + (i % SHARE - 3.5) * 14, y - 6 if y > oy else y + TILE + 6
    for cr, a, b, rx, *far in [l for l in rows(sel) if not l[0].startswith('open')]:
        mine = [n for n, e in nets.items() if e[0] == a and b in e[1:] and re.fullmatch(rx, name[n])]
        if not mine:
            raise SystemExit(f'{cr}: no signal of {a} to {b} matches {rx}')
        many = collections.Counter(); ends.clear()
        print(f'{cr}: {len(mine)} signals, {len(memo)} ways found so far', flush=True)      # about a second a way: minutes in all
        for n in sorted(mine, key=lambda n: at[n][a]):
            p, q = end(n, a, b, far), end(n, b, a, far); key = tuple(round(z / GRID) for z in p + q); many[key] += 1; key += (cr, many[key] // SHARE)
            if key not in memo:
                memo[key] = way(p, q, [x for x in legal if not used[x]], st)
            rep, ns = memo[key]; used.update(rep); k = f'{cr}__{n}'
            pts = [p] + rep + [q]; um = sum(abs(s[0] - t[0]) + abs(s[1] - t[1]) for s, t in zip(pts, pts[1:]))
            v.append(f'  DFF_X1 {k}__from (.CK(clk), .D({k}_t), .Q({k}_0), .QN({k}_t));'); put.append((f'{k}__from', *p)); wires += [f'{k}_t', f'{k}_0']
            put_at = [p] + [(s[0] + d[0], s[1] + d[1]) for s in rep for d in [apart(stand[s])] if not stand.update([s])]
            for i, s in enumerate(pts[:-1]):
                m = abs(pts[i + 1][0] - s[0]) + abs(pts[i + 1][1] - s[1])
                v.append(f'  {st[max(1, math.ceil(m / 25))][1]} {k}__b{i} (.A({k}_{i}), .Z({k}_{i + 1}));'); put.append((f'{k}__b{i}', *put_at[i])); wires.append(f'{k}_{i + 1}')
            v.append(f'  DFF_X1 {k}__to (.CK(clk), .D({k}_{len(pts) - 1}), .Q(), .QN());'); put.append((f'{k}__to', *q))
            tab.append((cr, k, name[n], f'{um:.0f}', str(len(rep)), f'{ns:.3f}'))
    print(f'wire ends moved along their edge for room: up to {moved[0]:.0f} um')
    lef(f, solid, os.path.join(out, 'trial.lef'))
    blocks = list(solid)
    with open(os.path.join(out, 'wires.v'), 'w') as o:
        o.write('module wires (clk);\n  input clk;\n' + ''.join(f'  wire {w};\n' for w in wires) + ''.join(f'  b_{q} {q} ();\n' for q in blocks) + '\n'.join(v) + '\nendmodule\n')
    with open(os.path.join(out, 'wires.tcl'), 'w') as o:
        o.write(f'set DIE {{{g(die, .19)} {g(die, 1.4)} {edge}}}\nset BLOCKS {{\n' + ''.join(f'  {{{q} {solid[q][0]} {solid[q][1]}}}\n' for q in blocks) + '}\nset CELLS {\n' + ''.join(f'  {{{c} {x:.2f} {y:.2f}}}\n' for c, x, y in put) + '}\n')
    with open(os.path.join(out, 'nets.tsv'), 'w') as o:
        o.write('crossing\tnet\tsignal\tum\trepeaters\tmodel_ns\n' + ''.join('\t'.join(t) + '\n' for t in tab))
    for cr in dict.fromkeys(t[0] for t in tab):
        l = [t for t in tab if t[0] == cr]; w = max(l, key=lambda t: float(t[5]))
        print(f'{cr}: {len(l)} signals, longest {max(float(t[3]) for t in l) / 1000:.2f} mm, repeaters up to {max(int(t[4]) for t in l)}, by the model up to {w[5]} ns ({w[2]})')


def report(floor, state, cut, name, sel, out):
    """measured.tsv (from wire.tcl: net, ns from the first buffer's input to the receiver) beside the plan. <cut>/<name>.tsv and <name>-wires.tsv are a run of
    bin/chip_cross.sh with the plan's wires: its slack holds every wire and the skew at that run's period; here this one wire is taken out and the measured one put in"""
    ns = {r[0]: float(r[1]) for r in rows(os.path.join(out, 'measured.tsv'))}
    wire = {(a, b): float(t) for a, b, t in rows(os.path.join(cut, f'{name}-wires.tsv'))}; slack = collections.defaultdict(list)
    f = chip_floor.Floor(floor, state)
    part = lambda u: f.of.get(u, u)
    for a, b, s, t in rows(os.path.join(cut, f'{name}.tsv')):
        if t != 'none': slack[s, part(a), part(b)].append((float(t), wire.get((a, b), 0.)))
    ends = {r[0]: r[1:3] for r in rows(sel) if r[0] != 'open'}
    print('| crossing | signals | longest mm | wire measured, longest ns | ns per mm over 2 mm | by the model, longest ns | assumed in the plan ns | slack in the plan ns | slack with the wire measured ns | signal |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|---|')
    by = collections.defaultdict(list)
    for r in rows(os.path.join(out, 'nets.tsv'))[1:]:
        by[r[0]].append((ns[r[1]], float(r[3]) / 1000, float(r[5]), r[2]))
    for cr, l in by.items():
        a, b = ends[cr]; t = [(sl + w - m, sl, w, s) for m, _, _, s in l for sl, w in slack.get((s, a, b), [])]
        long = sorted(m / mm for m, mm, _, _ in l if mm > 2); w = min(t) if t else ('-',) * 4; g = lambda v: v if v == '-' else f'{v:+.3f}'
        print(f'| {cr} | {len(l)} | {max(q[1] for q in l):.2f} | {max(q[0] for q in l):.3f} | {f"{long[len(long) // 2]:.3f}" if long else "-"} | {max(q[2] for q in l):.3f} | {w[2]} | {g(w[1])} | {g(w[0])} | {w[3]} |')


if __name__ == '__main__':
    {'plan': plan, 'report': report}[sys.argv[1]](*sys.argv[2:])
