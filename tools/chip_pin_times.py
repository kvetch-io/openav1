#!/usr/bin/env python3
"""chip_pin_times.py list <floor>/units.tsv <cut directory> <out.tsv> [block=unit ...]       the pins synth/chip/floor/pin_times.tcl is to time: a line a load pin in the block, or the output's driver
chip_pin_times.py table <pin_times.tsv> [unit=<layout>/pins_slack.tsv ...]                   the finished blocks' slack at their pins with the real times in place of the assumed ones

The layouts assume when a signal comes in and how much of the clock is used behind an output (docs/chip-layout-itx.md). Here both come from the whole decoder: the neighbour's gates and the
plan's wires, with derates. All clocks arrive at the same moment; what they differ by comes off."""
import collections, os, sys

P = 3.03
rows = lambda p: [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and not l.startswith('#')]


def lst(units, cut, out, *blocks):
    load = collections.defaultdict(dict); drv = {}
    for a, b, s, p in rows(os.path.join(cut, 'pins.tsv')): load[s][b] = p.split()
    for r in rows(os.path.join(cut, 'nets.tsv')): drv[r[0]] = (r[1], r[2])
    path = {r[0]: r[1].replace('.', '/') for r in rows(units)}; n = collections.Counter()
    with open(out, 'w') as o:
        for u, mod, port, s in rows(os.path.join(cut, 'ports.tsv')):
            if u not in blocks: continue
            if u in load.get(s, {}): ps, d = load[s][u], 'in'
            elif drv.get(s, ('',))[0] == u: ps, d = [drv[s][1] if drv[s][1].startswith(path[u]) else path[u] + '/' + drv[s][1]], 'out'
            else: n[u, 'unread or tied'] += 1; continue
            for p in ps: o.write(f'{u}\t{d}\t{port}\t{p}\n')
            n[u, d] += 1
    print(dict(n))


def table(times, *blocks):
    t = {}
    for u, d, port, lo, hi, sh, ss in rows(times):
        k = (u, d, port); lo, hi = float(lo), float(hi); sh, ss = (float(v) if abs(float(v)) < 1e6 else None for v in (sh, ss))
        if hi < -1e8 or ss is not None and ss < 0 and abs(ss + hi) < 0.006: continue                  # no arrival, or (as below) no path behind it
        q = (hi, lo) if d == 'in' else (P - hi - ss if ss is not None else None, sh - lo if sh is not None else None)
        if k in t: q = tuple(f(a, b) if None not in (a, b) else (a if b is None else b) for f, a, b in zip((max, min), t[k], q))
        t[k] = q
    print('unit\tdirection\tpins\tunread or no real time\tsetup as assumed\tpins below 0\tsetup real\tpins below 0\tworst pin\thold as assumed\tpins below 0\thold real\tpins below 0\tworst pin')
    for b in blocks:
        u, p = b.split('=')
        for d in ('in', 'out'):
            S, H, none = [], [], 0
            for dd, port, gs, gh, ss, sh in rows(p)[1:]:
                if dd != d: continue
                v = t.get((u, d, port))
                if v is None: none += 1; continue
                gs, gh, ss, sh = map(float, (gs, gh, ss, sh))
                if d == 'in' and ss < 0 and abs(ss + gs + sh - gh) < 0.002: none += 1; continue      # no path behind it: OpenSTA then gives 0 less the arrival as the slack
                if abs(ss) < 1e6 and v[0] is not None: S.append((ss + gs - v[0], ss, port, v[0]))
                if abs(sh) < 1e6 and v[1] is not None: H.append((sh + (v[1] - gh if d == 'in' else v[1] + gh), sh, port, v[1]))
            c = [u, d, len(S), none]
            for X in (S, H): w = min(X); c += [f'{min(x[1] for x in X):.3f}', sum(x[1] < 0 for x in X), f'{w[0]:.3f}', sum(x[0] < 0 for x in X), f'{w[2]} ({w[3]:.3f})']
            print('\t'.join(map(str, c)))


if __name__ == '__main__': {'list': lst, 'table': table}[sys.argv[1]](*sys.argv[2:])
