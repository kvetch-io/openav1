"""The empty floorplan as something OpenROAD can route (tools/chip_floor.py trial <dir>, K60-236): every part of the plan a black
box of its size, every signal between parts a net with a pin on each part's edge where the plan wants it. No cells, no
buffers, no clock; the top's power bars on metal7 and 8 as in synth/chip/floor/wire.tcl. With --cut the nets are the signals of that cut by name
(names.tsv), and those of --late, a table of bin/chip_cross.sh with the lower layers' wires, stay on metal7 and 8 where their slack is below 0. It answers: do the outlines and pins fit, does the global router find room, how long do the
wires get. It also prints an estimate of its own of where wires crowd (crowd), which must not decide between placements: see there. Written to <dir>: trial.lef, trial.v, trial.tcl, nets.tsv (net, driver, receivers).

Pins of the finished blocks (fixed.tsv) are those of their layouts. The others': copies of one layout all have theirs on one side, except the wires to a neighbour that every copy has on the same side. On metal5 (left and right edges) and metal6 (top and bottom), one every PITCH um, each as near as the others leave it to
the point of the edge closest to the net's other ends. A loose part's are spread over its area instead. A hardened part blocks metal1 to metal4, and metal5 and metal6 over
its cells (params.tsv: m56_over_macros), drawn as one piece in its middle. Metal7 and metal8 pass over it, metal9 and metal10 are kept for power. A loose part blocks nothing above metal4."""
import collections
import gzip
import math
import os

PITCH = 0.56


def spots(box, die, nets, loose, copies, own):
    """net -> {part: (x, y, edge)}: box: part -> (x, y, w, h)"""
    want = collections.defaultdict(list)
    for n, ends in nets.items():
        for e in ends:
            o = [q for q in ends if q != e and q != 'die'] or [e]
            tx = sum(box[q][0] + box[q][2] / 2 for q in o) / len(o); ty = sum(box[q][1] + box[q][3] / 2 for q in o) / len(o)
            x, y, w, h = box[e] if e != 'die' else (0, 0, die, die)
            px, py = min(max(tx, x), x + w), min(max(ty, y), y + h)
            d = {'L': px - x, 'R': x + w - px, 'B': py - y, 'T': y + h - py}
            if e == 'die':
                edge = min(d, key=d.get)
            else:                                             # the side that faces the other end: the largest overshoot, else the nearest
                over = {'L': x - tx, 'R': tx - x - w, 'B': y - ty, 'T': ty - y - h}
                edge = own(e, ends) or copies.get(e) or max(over, key=over.get)
            want[e].append((edge, py if edge in 'LR' else px, n))
    out = collections.defaultdict(dict)
    for e in loose:                                           # cells of the top: their ends lie all over the part's area
        x, y, w, h = box[e]; l = want.pop(e, [])
        m = max(1, math.ceil(math.sqrt(len(l) * w / h))); r = math.ceil(len(l) / m)
        aim = {n: [sum(box[q][k] + box[q][k + 2] / 2 for q in nets[n] if q not in (e, 'die')) / max(1, len([q for q in nets[n] if q not in (e, 'die')])) for k in (0, 1)] for _, _, n in l}
        order = sorted((n for _, _, n in l), key=lambda n: aim[n][0])
        for i in range(m):
            for j, n in enumerate(sorted(order[i * r:(i + 1) * r], key=lambda n: aim[n][1])):
                out[n][e] = (x + (i + 0.5) * w / m, y + (j + 0.5) * h / r, 'A')
    # the die's own pins stand across from the cells they serve. Lined up from the middle of the part to one side, 2,100 wires of the DRAM ports ran 1 mm along the edge (84 crowded cells, eb990c1c)
    want['die'] = [(k, out[n][q[0]][1 if k in 'LR' else 0] if q else v, n) for k, v, n in want['die'] for q in [[q for q in loose if q in out[n]]]]
    for e, l in want.items():
        x, y, w, h = box[e] if e != 'die' else (0, 0, die, die)
        by = collections.defaultdict(list)
        for edge, at, n in l:
            by[edge].append((at, n))
        room = {k: int(((h if k in 'LR' else w) - 4) / PITCH) for k in 'LRBT'}
        for k in 'LRBT':                                      # more pins than an edge holds: the outermost go round the corner
            by[k].sort()
            while len(by[k]) > room[k]:
                at, n = by[k].pop()
                j = max('LRBT', key=lambda q: room[q] - len(by[q]))
                if room[j] - len(by[j]) <= 0:
                    raise SystemExit(f'{e}: {len(l)} pins do not fit on its edges')
                by[j].append((at, n))
        for k, v in by.items():
            # a part not laid out yet: its pins up to four tracks apart, as the edge allows. On every track 436 wires of the line buffers left through 250 um of edge and crowded the top there (55fb240b)
            pitch = PITCH if e == 'die' else PITCH * min(4, max(1, room[k] // max(1, len(v))))
            v.sort(); a0 = (y if k in 'LR' else x) + 2; m = len(v); pos = []
            for i, (at, n) in enumerate(v):                   # left to right as near as possible, then back from the far end
                pos.append(max(at, pos[-1] + pitch if pos else a0))
            hi = a0 + room[k] * PITCH
            for i in range(m - 1, -1, -1):
                pos[i] = min(pos[i], hi); hi = pos[i] - pitch
            for p, (at, n) in zip(pos, v):
                out[n][e] = {'L': (x, p), 'R': (x + w, p), 'B': (p, y), 'T': (p, y + h)}[k] + (k,)
    return out


CELL = 100.0                                                  # um: grid of the crowding estimate


def crowd(f, box, die, nets, at, rounds=6):
    """Where the top's wires do not fit, in seconds and not hours: every net as a chain of its pins, every link one bend or two on
    a 100 um grid, moved off full cells for some rounds. IT DOES NOT RANK PLACEMENTS: it called the engines in pairs half as crowded as in one
    stack, and the router left three times the overflow (K60-236). A cell of 100 um averages over about 35 of the router's: it does not see wires bunched
    at a part's pins or in a strip of a channel (the metal6 wires through teg), nor the piece of metal5 / 6 a hardened part keeps as a block. Tracks: metal7 / metal8 everywhere, metal5 / metal6 where no hardened
    part blocks them, times the shares of params.tsv. Prints the full cells by the part they lie in, returns use / tracks"""
    import numpy as np
    n = int(die / CELL) + 1; P = f.par
    free = np.ones((n, n))
    for q, (x, y, w, h) in box.items():
        if f.parts[q].kind == 'hard':                         # the share of the cell's edge that the part leaves open
            for i in range(int(x / CELL), min(n, int((x + w) / CELL) + 1)):
                for j in range(int(y / CELL), min(n, int((y + h) / CELL) + 1)):
                    ox = min(x + w, (i + 1) * CELL) - max(x, i * CELL); oy = min(y + h, (j + 1) * CELL) - max(y, j * CELL)
                    free[i, j] -= (1 - P['m56_over_macros'] * f.parts[q].macro_um2 / f.parts[q].area) * max(0, ox) * max(0, oy) / CELL ** 2
    mm = CELL / 1000
    cap = [mm * (P['tracks_m7'] * P['share_m78'] + P['tracks_m5'] * P['share_m56'] * free), mm * (P['tracks_m8'] * P['share_m78'] + P['tracks_m6'] * P['share_m56'] * free)]
    links = collections.Counter()
    for name, e in at.items():
        pts = [(int(p[0] / CELL), int(p[1] / CELL)) for p in e.values()]
        done, todo = [pts[0]], pts[1:]
        while todo:
            a, b = min(((a, b) for a in done for b in todo), key=lambda t: abs(t[0][0] - t[1][0]) + abs(t[0][1] - t[1][1]))
            todo.remove(b); done.append(b)
            if a != b:
                links[a, b] += 1
    use = [np.zeros((n, n)), np.zeros((n, n))]; old = [np.zeros((n, n)), np.zeros((n, n))]; way = {}
    seg = lambda a, b: slice(min(a, b), max(a, b) + 1)

    def lay(path, k):
        for hv, c, a, b in path:
            if hv == 0:
                use[0][seg(a, b), c] += k
            else:
                use[1][c, seg(a, b)] += k
    for r in range(rounds):
        for l, k in links.items():
            if l in way:
                if not any((use[0][seg(a, b), c] > cap[0][seg(a, b), c]).any() if hv == 0 else (use[1][c, seg(a, b)] > cap[1][c, seg(a, b)]).any() for hv, c, a, b in way[l]):
                    continue
                lay(way[l], -k)
            (x, y), (u, v) = l
            cost = lambda path: sum((1 + old[hv][s] + 20 * np.maximum(0, (use[hv][s] + k) / cap[hv][s] - 0.9)).sum() for hv, s in ((hv, (seg(a, b), c) if hv == 0 else (c, seg(a, b))) for hv, c, a, b in path))
            cand = []
            reach = 8 + 6 * r                                 # how far outside the straight box a detour may go, in cells
            for c in sorted(set(int(q) for q in np.linspace(max(0, min(x, u) - reach), min(n - 1, max(x, u) + reach), 10)) | {x, u}):
                cand.append([(0, y, x, c), (1, c, y, v), (0, v, c, u)])
            for c in sorted(set(int(q) for q in np.linspace(max(0, min(y, v) - reach), min(n - 1, max(y, v) + reach), 10)) | {y, v}):
                cand.append([(1, x, y, c), (0, c, x, u), (1, u, c, v)])
            cand = [[p for p in q if p[2] != p[3]] for q in cand]
            way[l] = min(cand, key=cost); lay(way[l], k)
        full = [use[i] / cap[i] for i in (0, 1)]
        for i in (0, 1):
            old[i] += 2 * np.maximum(0, full[i] - 1)
        print(f'round {r + 1}: {sum(int((q > 1).sum()) for q in full)} cell directions of {2 * n * n} over their tracks, worst {max(q.max() for q in full):.2f}, wire {sum(u.sum() for u in use) * CELL / 1e6:.1f} m', flush=True)
    where = collections.Counter()
    for i in (0, 1):
        for a, b in zip(*np.nonzero(full[i] > 1)):
            cx, cy = (a + 0.5) * CELL, (b + 0.5) * CELL
            q = next((q for q, (x, y, w, h) in box.items() if x <= cx <= x + w and y <= cy <= y + h), 'channel')
            where[q, 'across' if i == 0 else 'up'] += 1
    for (q, d), k in where.most_common(12):
        print(f'  over in {q}, {d}: {k} cells')
    return full


def laid_out(f, box, nets, name, cut):
    """net -> {part: (x, y, edge)} for the finished blocks, whose pins are where their layouts have them (fixed_pins.tsv.gz, tools/chip_floor_pins.py), and how each is turned: of the four ways
    that keep rows and pin layers the one with the shortest wires to the middle of the other ends. Two copies may be turned differently, the layout is one"""
    at, turn = collections.defaultdict(dict), {}
    if not f.fixed or not name:
        return at, turn
    where = collections.defaultdict(dict)
    for l in gzip.open(os.path.join(f.dir, 'fixed_pins.tsv.gz'), 'rt'):
        b, q, x, y, k = l.rstrip('\n').split('\t'); where[b][q] = (float(x), float(y), k)
    port = collections.defaultdict(lambda: collections.defaultdict(list))
    for l in open(os.path.join(cut, 'ports.tsv')):
        u, t, q, g = l.rstrip('\n').split('\t'); port[u][g].append((t.split('$')[0], q))
    loose = collections.Counter()
    for e, p in f.parts.items():
        if p.kind != 'hard' or p.master not in f.fixed:
            continue
        x, y, w, h = box[e]; mine = {}
        for n, ends in nets.items():
            if e not in ends:
                continue
            q = [where[b][q] for b, q in port[p.units[0]].get(name[n], []) if q in where.get(b, ())]
            if q:
                o = [box[z] for z in ends if z not in (e, 'die')]
                mine[n] = q, (sum(b[0] + b[2] / 2 for b in o) / len(o), sum(b[1] + b[3] / 2 for b in o) / len(o)) if o else None
            else:
                loose[e] += 1                                 # registers beside the block that belong to its part (the frame settings' copy, the reset's): their wires end at its edge
        spot = lambda q, mx, my: (x + (w - q[0] if mx else q[0]), y + (h - q[1] if my else q[1]), {'L': 'R', 'R': 'L'}.get(q[2], q[2]) if mx and q[2] in 'LR' else {'B': 'T', 'T': 'B'}[q[2]] if my and q[2] in 'BT' else q[2])
        far = lambda s, t: abs(s[0] - t[0]) + abs(s[1] - t[1])
        cost = {(mx, my): sum(min(far(spot(q, mx, my), t) for q in qs) for qs, t in mine.values() if t) for mx in (0, 1) for my in (0, 1)}
        mx, my = min(cost, key=cost.get); turn[e] = ('R0', 'MX', 'MY', 'R180')[2 * mx + my]
        for n, (qs, t) in mine.items():
            at[n][e] = min((spot(q, mx, my) for q in qs), key=lambda s: far(s, t) if t else 0)
        print(f'{e}: {p.master} turned {turn[e]}, {len(mine)} signals at its own pins, {loose[e]} at registers beside it, {sum(far(at[n][e], t) for n, (_, t) in mine.items() if t) / 1e6:.2f} m to the other ends (the other ways {", ".join(f"{v / 1e6:.2f}" for v in sorted(cost.values())[1:])})')
    return at, turn


def pins_of(f, nets, name=None, cut=None):
    """where the plan has its parts and every net its pins: part -> (x, y, w, h), the die's side, net -> {part: (x, y, edge)}, part -> [(net, x, y, edge)].
    nets: name -> [driving part, receiving parts...]. With name (net -> signal) and the cut's directory the finished blocks have their real pins"""
    plan = [l.rstrip('\n').split('\t') for l in open(os.path.join(f.dir, f'plan-{f.name}.tsv'))][1:]
    box = {r[0]: tuple(map(float, r[2:6])) for r in plan}
    edge = f.par['edge_um']
    die = max(max(b[0] + b[2], b[1] + b[3]) for b in box.values()) + edge + f.par['channel_um'] / 2
    sides = {}                                                # copies of one layout have one pin side: the one towards most of their wires
    for v in f.arrays.values():
        if len(v) > 1:
            far = collections.Counter()
            for e in nets.values():
                if any(q in v for q in e):
                    far.update(q for q in e if q not in v and q != 'die')
            n = sum(far.values()) or 1
            dx, dy = (sum(c * (box[q][k] + box[q][k + 2] / 2) for q, c in far.items()) / n - sum(box[q][k] + box[q][k + 2] / 2 for q in v) / len(v) for k in (0, 1))
            tall = len({box[q][0] for q in v}) == 1           # stacked: a side that no copy hides from another
            sides.update({q: ('L' if dx < 0 else 'R') if tall else ('B' if dy < 0 else 'T') for q in v})
    # ... but the wires to one neighbour go on the side that faces it when that is the same side in every copy (uch and vch have their
    # mi_store on the right and all else on the left): the layout is still one
    group = {q: v for v in f.arrays.values() if len(v) > 1 for q in v}
    alias = {q: (k, i) if len(v) > 1 and len(v) == 2 else q for k, v in f.arrays.items() for i, q in enumerate(v)}
    alias.update((q, q) for q, p in f.parts.items() if p.between)
    seen = collections.defaultdict(lambda: collections.defaultdict(set))

    def role(e, ends):                                        # the net's other ends as every copy sees them: its own twin of a pair by the pair's name
        i = group[e].index(e)
        return tuple(sorted({(alias[q][0] if isinstance(alias[q], tuple) and alias[q][1] == i else q) for q in ends if q != 'die' and q not in group[e]}))

    def face(e, ends):
        o = [q for q in ends if q != e and q != 'die' and q not in group[e]]
        if not o:
            return None
        tx = sum(box[q][0] + box[q][2] / 2 for q in o) / len(o); ty = sum(box[q][1] + box[q][3] / 2 for q in o) / len(o); x, y, w, h = box[e]
        over = {'L': x - tx, 'R': tx - x - w, 'B': y - ty, 'T': ty - y - h}
        k = max(over, key=over.get)                           # a side another copy stands before is no use: the wires would cross that copy
        return k if k in ('LR' if len({box[q][0] for q in group[e]}) == 1 else 'BT') else None
    for ends in nets.values():
        for e in ends:
            if e in group:
                seen[tuple(group[e])][role(e, ends)].add((e, face(e, ends)))

    def own(e, ends):
        if e not in group:
            return None
        two = [q for q in ends if q in group[e]]               # copies side by side in a row, two and two, every second one mirrored (the layout is still one): what only the two of a pair share goes straight
        if len(ends) == 2 == len(two) and len({box[q][1] for q in group[e]}) == 1 and len(group[e]) > 2:      # across the gap between them (the engines' frame registers, one bank for each two of them)
            v = sorted(group[e], key=lambda q: box[q][0]); i, j = sorted(v.index(q) for q in two)
            if i % 2 == 0 and j == i + 1:
                return 'R' if v.index(e) == i else 'L'
        s = seen[tuple(group[e])][role(e, ends)]
        return next(iter(s))[1] if len({q for q, _ in s}) == len(group[e]) and len({k for _, k in s}) == 1 else None
    at = spots(box, die, nets, [q for q in box if f.parts[q].kind == 'loose'], sides, own)
    for n, e in laid_out(f, box, nets, name, cut)[0].items():
        at[n].update(e)
    for q, p in f.parts.items():                              # a strip's cells stand across from the pins they serve: in four rows, each as near as the others leave it
        if p.between:
            x, y, w, h = box[q]; k = 0 if w > h else 1; mine = []
            for n, e in at.items():
                if q in e:
                    o = [v[k] for z, v in e.items() if z in p.between] or [v[k] for z, v in e.items() if z != q]; mine.append((sum(o) / len(o), n))
            lo, hi = box[q][k] + 1, box[q][k] + box[q][k + 2] - 1
            for r in range(4):
                v = sorted(mine)[r::4]; pos = []
                for t, _ in v:
                    pos.append(max(t, pos[-1] + PITCH if pos else lo))
                top = hi
                for i in range(len(v) - 1, -1, -1):
                    pos[i] = min(pos[i], top); top = pos[i] - PITCH
                for t, (_, n) in zip(pos, v):
                    c = box[q][1 - k] + box[q][3 - k] * (r + .5) / 4; at[n][q] = (t, c, 'A') if k == 0 else (c, t, 'A')
    pins = collections.defaultdict(list)
    for n, e in at.items():
        for q, (x, y, k) in e.items():
            pins[q].append((n, x, y, k))
    return box, die, at, pins


def trial(f, d, cut=None, late=None):
    os.makedirs(d, exist_ok=True)
    nets, i, name = {}, 0, {}
    read = lambda p: [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and l[0] != '#']
    if cut:
        for i, (sig, a, pin, reg, to) in enumerate(read(os.path.join(cut, 'nets.tsv'))):
            a = f.of.get(a, a); t = [x for x in sorted({f.of.get(u, u) for u in to.split(',')} - {a}) if x == 'die' or x in f.parts]
            if t and (a == 'die' or a in f.parts):
                nets[f'n{i}'] = [a] + t; name[f'n{i}'] = sig
    else:
        for n, a, reg, to in f.bundles:
            for _ in range(n):
                nets[f'n{i}'] = [a] + to; i += 1
    under = {}
    for a, b, sig, t in read(late) if late else []:
        if t != 'none' and float(t) < 0 and f.of.get(a, a) != f.of.get(b, b): under[sig] = min(float(t), under.get(sig, 0))
    high = [n for n in nets if name.get(n) in under]
    with open(os.path.join(d, 'names.tsv'), 'w') as o:
        o.write('net\tsignal\tslack_low_ns\n' + ''.join(f'{n}\t{s}\t{under.get(s, "")}\n' for n, s in name.items()))
    box, die, at, pins = pins_of(f, nets, name, cut); edge = f.par['edge_um']
    g = lambda v, p: round(round(v / p) * p, 3)
    with open(os.path.join(d, 'trial.lef'), 'w') as o:
        o.write('VERSION 5.7 ;\nBUSBITCHARS "[]" ;\nDIVIDERCHAR "/" ;\n')
        for q, (x, y, w, h) in box.items():
            o.write(f'MACRO b_{q}\n  CLASS BLOCK ;\n  ORIGIN 0 0 ;\n  SIZE {w:.3f} BY {h:.3f} ;\n  SYMMETRY X Y ;\n')
            for i, (n, px, py, k) in enumerate(sorted(pins[q], key=lambda t: t[1:3])):
                deep = i % 5 * 3.0                            # five rows of pins, 12 um deep: the router's first draft runs every wire along its pin's row, and stops for good at 1,300 in one cell (engine 0's lower edge)
                px += {'L': deep, 'R': -deep}.get(k, 0); py += {'B': deep, 'T': -deep}.get(k, 0)
                px, py = g(min(max(px - x, 0.5), w - 0.5), 0.005), g(min(max(py - y, 0.5), h - 0.5), 0.005)
                r = (px - 0.5, py - 0.07, px + 0.5, py + 0.07) if k in 'LRA' else (px - 0.07, py - 0.5, px + 0.07, py + 0.5)
                way = 'OUTPUT' if nets[n][0] == q else 'INPUT'
                o.write(f'  PIN {n}\n    DIRECTION {way} ;\n    USE SIGNAL ;\n    PORT\n      LAYER metal{5 if k in "LRA" else 6} ;\n        RECT {r[0]:.3f} {r[1]:.3f} {r[2]:.3f} {r[3]:.3f} ;\n    END\n  END {n}\n')
            o.write('  OBS\n')
            for m in range(1, 5):
                o.write(f'    LAYER metal{m} ;\n      RECT 1.5 1.5 {w - 1.5:.3f} {h - 1.5:.3f} ;\n')
            if f.parts[q].kind == 'hard':                     # metal5 and metal6 are the part's own over its cells: a middle piece of the size of its memories' rest
                k = math.sqrt(1 - f.par['m56_over_macros'] * f.parts[q].macro_um2 / f.parts[q].area)
                for m in (5, 6):
                    o.write(f'    LAYER metal{m} ;\n      RECT {max(1.5, w * (1 - k) / 2):.3f} {max(1.5, h * (1 - k) / 2):.3f} {min(w - 1.5, w * (1 + k) / 2):.3f} {min(h - 1.5, h * (1 + k) / 2):.3f} ;\n')
            o.write(f'  END\nEND b_{q}\n')
        o.write('END LIBRARY\n')
    with open(os.path.join(d, 'trial.v'), 'w') as o:
        io = [(n, 'input' if e[0] == 'die' else 'output') for n, e in nets.items() if 'die' in e]
        o.write('module trial (' + ', '.join(n for n, _ in io) + ');\n' + ''.join(f'  {w} {n};\n' for n, w in io))
        o.write(''.join(f'  wire {n};\n' for n, e in nets.items() if 'die' not in e))
        for q in box:
            o.write(f'  b_{q} {q} (' + ', '.join(f'.{n}({n})' for n, *_ in pins[q]) + ');\n')
        o.write('endmodule\n')
    with open(os.path.join(d, 'nets.tsv'), 'w') as o:
        for n, e in nets.items():
            o.write(f'{n}\t{e[0]}\t{",".join(e[1:])}\n')
    with open(os.path.join(d, 'trial.tcl'), 'w') as o:
        o.write(f'''# written by tools/chip_floor.py trial --state {f.state}: the empty floorplan, routed (K60-236)
read_lef $::env(TR_TECH_LEF)
read_lef /w/trial.lef
read_verilog /w/trial.v
link_design trial
set t0 [clock seconds]
proc note {{what}} {{ set hwm ?; set s [open /proc/self/status]; regexp {{VmHWM:\\s+(\\d+)}} [read $s] -> hwm; close $s; puts "TRIAL $what: [expr {{[clock seconds] - $::t0}}] s, peak $hwm kB" }}
initialize_floorplan -die_area {{0 0 {g(die, 0.19)} {g(die, 1.4)}}} -core_area {{{edge} {edge} {die - edge:.3f} {die - edge:.3f}}} -site FreePDK45_38x28_10R_NP_162NW_34O
make_tracks
proc put {{n x y}} {{ set i [[ord::get_db_block] findInst $n]; $i setLocation [ord::microns_to_dbu $x] [ord::microns_to_dbu $y]; $i setPlacementStatus FIRM }}
''')
        for q, (x, y, w, h) in box.items():
            o.write(f'put {q} {x} {y}\n')
        for n, x, y, k in pins['die']:
            o.write(f'place_pin -pin_name {n} -layer metal{5 if k in "LR" else 6} -location {{{g(x, 0.005)} {g(y, 0.005)}}} -force_to_die_boundary\n')
        o.write('set HIGH {' + ' '.join(high) + '}\n')
        o.write('''note floorplan
add_global_connection -net VDD -pin_pattern ^VDD$ -power
add_global_connection -net VSS -pin_pattern ^VSS$ -ground
set_voltage_domain -name CORE -power VDD -ground VSS
define_pdn_grid -name grid -voltage_domains CORE -pins metal8
add_pdn_stripe -grid grid -layer metal7 -width 1.4 -pitch 30 -offset 2
add_pdn_stripe -grid grid -layer metal8 -width 1.4 -pitch 30 -offset 2
add_pdn_connect -grid grid -layers {metal7 metal8}
pdngen
note power
set_global_routing_layer_adjustment metal7-metal8 0.2
set b [ord::get_db_block]
# This router holds no single net to a layer. So the late signals go first and alone on metal7 and 8 (pass first); then everything else around them, each of their wires an
# obstacle one track wide (pass rest)
if {$::env(TR_PASS) eq "first"} {
    foreach n $HIGH { grt::add_net_to_route [$b findNet $n] }
    set_routing_layers -signal metal7-metal8
    global_route -verbose -allow_congestion -congestion_iterations 20 -congestion_report_file /w/congestion-first.rpt
    write_guides /w/first.guide; report_wire_length -net $HIGH -global_route -file /w/wirelength-first.csv
    note first; exit
}
set k 0
if {[llength $HIGH]} {
    foreach n $HIGH { [$b findNet $n] setSpecial }
    set f [open /w/first.guide]
    while {[gets $f l] >= 0} { if {[llength $l] != 5} { continue }
        lassign $l x0 y0 x1 y1 m; if {$m ni {metal7 metal8}} { continue }
        set layer [[ord::get_db_tech] findLayer $m]; set w [ord::microns_to_dbu 0.2]
        if {$m eq "metal7"} { set c [expr {($y0 + $y1) / 2}]; set y0 [expr {$c - $w}]; set y1 [expr {$c + $w}] } else { set c [expr {($x0 + $x1) / 2}]; set x0 [expr {$c - $w}]; set x1 [expr {$c + $w}] }
        odb::dbObstruction_create $b $layer $x0 $y0 $x1 $y1; incr k
    }
    close $f
}
puts "TRIAL signals routed first on metal7 and 8: [llength $HIGH], now $k obstacles"
set_routing_layers -signal metal5-metal8
set_global_routing_layer_adjustment metal5-metal6 0.5
global_route -verbose -allow_congestion -congestion_iterations 20 -congestion_report_file /w/congestion.rpt
note routed
report_wire_length -net * -global_route -file /w/wirelength.csv
write_guides /w/route.guide
write_def /w/trial.def
note done
''')
    print(f'{d}: {len(box)} parts, {len(nets)} nets, die {die:.0f} um')
    crowd(f, box, die, nets, at)
