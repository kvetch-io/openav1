#!/usr/bin/env python3
"""chip_trunk.py plan <floor directory> <state> <registers.tsv> <out directory> [<registers a tap>]
chip_trunk.py report <out directory> <pairs.tsv>
chip_trunk.py crossings <out directory> <prefix of -setup.tsv and -hold.tsv> <ns>...

The chip's clock from the middle of the die to a tap over every piece of about 1,630 registers, as real wires (docs/chip-floorplan.md, "The clock between the blocks", K60-297): a tree that
halves the taps again and again, buffers only where cells can stand, wires on metal7 and 8. plan writes what bin/chip_wire_trial.sh routes, extracts and times; report: when the clock reaches
each tap with derates, and how far apart two parts are that exchange signals (pairs.tsv: part, part), the common part of their way not counted.

registers.tsv: part, clock pins. Taps stand on a grid in their part (ASSUMED: registers evenly spread); itx2d's ten where its trial had them."""
import collections, math, os, re, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_floor, chip_floor_trial, chip_wire_trial as W  # noqa: E402

ITX = [(150.2, 308), (161.9, 466.5), (513.6, 183.2), (436.9, 548), (614.1, 539), (213.7, 873.2), (190.2, 1073.6), (318.5, 955.3), (497.9, 811.2), (532.9, 1018.9)]
LIB = os.path.expanduser('~/chiplib/orfs/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib')
LEAF, REACH = int(os.environ.get('TRUNK_LEAF', 6)), 1100.                                        # taps one buffer drives, um from it to the farthest


def pieces(x, y, w, h, n):
    if n == 1: return [(x + w / 2, y + h / 2)]
    a = n // 2; return pieces(x, y, w * a / n, h, a) + pieces(x + w * a / n, y, w * (n - a) / n, h, n - a) if w > h else pieces(x, y, w, h * a / n, a) + pieces(x, y + h * a / n, w, h * (n - a) / n, n - a)


def plan(floor, state, regs, out, each='1630'):
    os.makedirs(out, exist_ok=True); f = chip_floor.Floor(floor, state); box, die, _, _ = chip_floor_trial.pins_of(f, {}, {}, None)
    solid, tiles, legal = W.places(f, box, die, ['rs']); st = W.stages(LIB)
    taps, used, stand = [], collections.Counter(), collections.Counter()
    for q, n in W.rows(regs):
        x, y, w, h = box[q]; k = max(1, round(int(n) / float(each)))
        for i, (a, b) in enumerate([(x + u, y + v) for u, v in ITX] if q == 'itx' and k == 10 else pieces(x, y, w, h, k)):
            if q == 'rs': a, b = min(legal, key=lambda p: abs(p[0] - a) + abs(p[1] - b))
            taps.append((q, i, a, b))
    far = lambda p, l: max(abs(p[0] - t[2]) + abs(p[1] - t[3]) for t in l); free = lambda: [p for p in legal if used[p] < W.SHARE]
    v, put, parent, wires, nb, conn, chains = [], [], {}, [], [0], {}, []

    def buf(p, cell, net, up):
        used[p] += 1; d = W.apart(stand[p]); stand[p] += 1; nb[0] += 1; b = f'b{nb[0]}'; wires.append(b + 'z')
        v.append(f'  {cell} {b} (.A({net}), .Z({b}z));'); put.append((b, p[0] + d[0], p[1] + d[1])); parent[b] = up; return b

    def grow(l, src, up, net):                                # the taps l, fed from the place src by the buffer up over net
        p = min(free(), key=lambda p: far(p, l)) if len(l) <= LEAF else None
        if p and far(p, l) <= REACH:
            b = chain(src, p, up, net); b = buf(p, 'BUF_X16', b + 'z', b)
            for t in l: conn[t[:2]] = b
            return
        i = 2 + (max(t[3] for t in l) - min(t[3] for t in l) > max(t[2] for t in l) - min(t[2] for t in l)); l = sorted(l, key=lambda t: t[i]); a = len(l) // 2
        m = [sum(f(t[k] for t in l) for f in (min, max)) / 2 for k in (2, 3)]; p = min(free(), key=lambda p: abs(p[0] - m[0]) + abs(p[1] - m[1]))
        b = chain(src, p, up, net); b = buf(p, 'BUF_X32', b + 'z', b)
        for h in (l[:a], l[a:]): grow(h, p, b, b + 'z')

    def chain(a, b, up, net):                                 # repeaters on the way; the last one is the caller's
        rep, ns = W.way(a, b, free(), st); pts = [a] + rep + [b]
        for i, r in enumerate(rep): m = abs(pts[i + 2][0] - r[0]) + abs(pts[i + 2][1] - r[1]); up = buf(r, st[max(1, math.ceil(m / 25))][1], net, up); net = up + 'z'
        chains.append(len(rep)); return up
    c = min(free(), key=lambda p: abs(p[0] - die / 2) + abs(p[1] - die / 2)); v.append('  DFF_X1 root (.CK(clk), .D(rt), .Q(r0), .QN(rt));'); put.append(('root', c[0] - 20, c[1])); wires += ['rt', 'r0']
    b = buf(c, 'BUF_X32', 'r0', ''); grow(taps, c, b, b + 'z')
    pin, port, lib = collections.defaultdict(str), collections.defaultdict(list), []
    for q, i, a, d in taps:
        if q in solid:                                        # the tap is the block's pin, on metal7 over it, in the middle between two power bars (60 + 2 + 15 k um)
            d = 62.7 + 7.5 + 15 * round((d - 70.2) / 15); x, y = (round(round((v - b) / .005) * .005, 3) for v, b in ((a, box[q][0]), (d, box[q][1])))          # on the manufacturing grid
            pin[q] += f'  PIN t{i}\n    DIRECTION INPUT ;\n    USE SIGNAL ;\n    PORT\n      LAYER metal7 ;\n        RECT {x - .8:.3f} {y - .2:.3f} {x + .8:.3f} {y + .2:.3f} ;\n    END\n  END t{i}\n'; port[q].append((f't{i}', conn[q, i] + 'z'))
        else: v.append(f'  DFF_X1 tap_{q}_{i} (.CK(clk), .D({conn[q, i]}z), .Q(), .QN());'); put.append((f'tap_{q}_{i}', a, d))
    W.lef(f, solid, os.path.join(out, 'trial.lef'), pin); g = lambda x, p: round(round(x / p) * p, 3)
    with open(os.path.join(out, 'trial.lib'), 'w') as o:
        o.write('library (trial) {\n  delay_model : table_lookup;\n  time_unit : "1ns";\n  voltage_unit : "1V";\n  current_unit : "1mA";\n  pulling_resistance_unit : "1kohm";\n  capacitive_load_unit (1,ff);\n' + ''.join(l for l in open(LIB) if re.match(r'\s*(input|output|slew_lower|slew_upper)_threshold_pct_(rise|fall)\s*:|\s*slew_derate_from_library\s*:', l)))          # the cells' own thresholds
        for q in solid: o.write(f'  cell (b_{q}) {{\n    area : 1;\n' + ''.join(f'    pin ({n}) {{ direction : input; capacitance : 3.0; }}\n' for n, _ in port[q]) + '  }\n')
        o.write('}\n')
    with open(os.path.join(out, 'wires.v'), 'w') as o:
        o.write('module wires (clk);\n  input clk;\n' + ''.join(f'  wire {w};\n' for w in wires) + ''.join(f'  b_{q} {q} ({", ".join(f".{n}({w})" for n, w in port[q])});\n' for q in solid) + '\n'.join(v) + '\nendmodule\n')
    with open(os.path.join(out, 'wires.tcl'), 'w') as o:
        o.write(f"set DIE {{{g(die, .19)} {g(die, 1.4)} {f.par['edge_um']}}}\nset BLOCKS {{\n" + ''.join(f'  {{{q} {solid[q][0]} {solid[q][1]}}}\n' for q in solid) + '}\nset CELLS {\n' + ''.join(f'  {{{c} {x:.2f} {y:.2f}}}\n' for c, x, y in put) + '}\n')
    with open(os.path.join(out, 'tree.tsv'), 'w') as o:
        o.write(''.join(f'{b}\t{u}\n' for b, u in parent.items()) + ''.join(f'{q}/t{i}\t{conn[q, i]}\n' if q in solid else f'tap_{q}_{i}/D\t{conn[q, i]}\n' for q, i, _, _ in taps))
    with open(os.path.join(out, 'measure.tcl'), 'w') as o:
        o.write('''source /d/derates.tcl; set sta_report_default_digits 4; set o [open /w/arrivals.tsv w]
report_check_types -max_slew -max_capacitance -violators > /w/limits.txt
foreach on {0 1} { derates $on
  set l {}; set f [open /w/tree.tsv]; while {[gets $f a] >= 0} { set n [lindex [split $a "\\t"] 0]; lappend l [expr {[string match b\\[0-9\\]* $n] && ![string match */* $n] ? "$n/Z" : $n}] }; close $f
  foreach n $l { sta::redirect_string_begin; report_arrival [get_pins $n]; set t [sta::redirect_string_end]
    if {[regexp { r ([-0-9.]+):([-0-9.]+)} $t -> a b]} { puts $o "$on\\t$n\\t$a\\t$b" } else { error "no arrival at $n: $t" } } }
close $o; report_wire_length -net * -detailed_route -file /w/wire.csv; puts "WIRE trunk measured"
''')
    print(f'{len(taps)} taps in {len({t[0] for t in taps})} parts, {nb[0]} buffers, {sum(chains)} of them repeaters')


def report(out, pairs):
    up = {r[0]: (r + [''])[1] for r in W.rows(os.path.join(out, 'tree.tsv'))}; t = [{}, {}]
    for q, n, a, b in W.rows(os.path.join(out, 'arrivals.tsv')): t[int(q)][n[:-2] if n.endswith('/Z') else n] = (float(a), float(b))
    taps = [n for n in up if '/' in n]; part = lambda n: n.split('/')[0].split('tap_')[-1].rsplit('_', 1)[0] if n.startswith('tap_') else n.split('/')[0]
    way = lambda n: (way(up[n]) if up.get(n) else []) + [n]; W_ = {n: way(n) for n in taps}; plain = {n: t[0][n][1] for n in taps}; top = max(plain.values())
    print(f'taps {len(taps)}, plain arrival {min(plain.values()):.3f} to {top:.3f}, mean {sum(plain.values()) / len(taps):.3f}; buffers on the way {min(map(len, W_.values())) - 1} to {max(map(len, W_.values())) - 1}')
    early = {n: t[1][n][0] + .9 * (top - plain[n]) for n in taps}; late = {n: t[1][n][1] + 1.05 * (top - plain[n]) for n in taps}         # the blocks make up for what a tap comes early, with small buffers behind it

    def apart(a, b):
        c = [x for x, y in zip(W_[a], W_[b]) if x == y]; return late[a] - early[b] - (t[1][c[-1]][1] - t[1][c[-1]][0])
    by = collections.defaultdict(list)
    for n in taps: by[part(n)].append(n)
    res = {}
    for a, b in {tuple(r[:2]) for r in W.rows(pairs)}:
        if a in by and b in by: res[a, b] = max((apart(x, y), x, y) for x in by[a] for y in by[b])
    for k, v in sorted(res.items(), key=lambda q: -q[1][0])[:12]: print(f'{k[0]} > {k[1]}\t{v[0]:.3f}\t{v[1]}\t{v[2]}')
    with open(os.path.join(out, 'apart.tsv'), 'w') as o: o.write(''.join(f'{a}\t{b}\t{v[0]:.4f}\n' for (a, b), v in res.items()))
    ins = {q: max(apart(x, y) for x in l for y in l if x != y) for q, l in by.items() if len(l) > 1}; print('inside a part, between its taps:', ', '.join(f'{q} {v:.3f}' for q, v in sorted(ins.items(), key=lambda q: -q[1])))


def crossings(out, ends, *inside):
    """what the crossings (ends-setup.tsv, ends-hold.tsv of chip_skew.py) say to the trunk plus a tree in every block whose registers are `inside` ns apart behind their taps, derated. The worst of
    both added up, which is more than one pair of registers will see. A hold miss is saved by a delay at the end if setup there has the time, or at the block's pin"""
    t = {(a, b): float(v) for a, b, v in W.rows(os.path.join(out, 'apart.tsv'))}
    d = {n: {(a, b, e): float(s) for a, b, s, _, e in W.rows(f'{ends}-{n}.tsv')} for n in ('setup', 'hold')}
    print('inside\tworst pair\tsetup misses\thold misses\tnot to be saved at the end\tsetup misses by pair')
    for v in map(float, inside):
        u = {k for k, s in d['setup'].items() if k[:2] in t and s < t[k[:2]] + v}; h = {k: t[k[:2]] + v - s for k, s in d['hold'].items() if k[:2] in t and s < t[k[:2]] + v}
        bad = {k for k, x in h.items() if k not in u and d['setup'].get(k, 9) - x * 1.05 / .9 < t[k[:2]] + v}
        print(f'{v}\t{max(t.values()) + v:.3f}\t{len(u)}\t{len(h)}\t{len(bad)}\t' + '; '.join(f'{a}>{b} {c}' for (a, b), c in collections.Counter(k[:2] for k in u).most_common(9)))
        if bad: print('\tnot to be saved at the end: ' + '; '.join(f'{a}>{b} {c}' for (a, b), c in collections.Counter(k[:2] for k in bad).most_common(9)))


if __name__ == '__main__':
    {'plan': plan, 'report': report, 'crossings': crossings}[sys.argv[1]](*sys.argv[2:])
