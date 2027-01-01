#!/usr/bin/env python3
"""chip_pin_times.py list <cut directory> <out.tsv> <unit> ...                             the pins synth/chip/floor/pin_times.tcl is to time: a line a load pin in the block, or the output's driver
chip_pin_times.py table <pin_times.tsv> [unit[,unit ...]=<layout>/pins_slack.tsv ...]                 the finished blocks' slack at their pins with the real times in place of the assumed ones
chip_pin_times.py layout <pin_times.tsv> <unit> <out.tcl> [<ns>]                              the real times as settings of the block's layout file (synth/chip/lay/), with that much
                                                                                             difference between its clock and the neighbours'; OFF=<ns> takes it off in the table

The layouts assume when a signal comes in and how much of the clock is used behind an output (docs/chip-layout-itx.md). Here both come from the whole decoder: the neighbour's gates and the
plan's wires, with derates. All clocks arrive at the same moment; what they differ by comes off."""
import collections, os, sys

P = 3.03
rows = lambda p: [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and not l.startswith('#')]


def lst(cut, out, *blocks):
    load = collections.defaultdict(dict); drv = {}
    for a, b, s, p in rows(os.path.join(cut, 'pins.tsv')): load[s][b] = p.split()
    for r in rows(os.path.join(cut, 'nets.tsv')): drv[r[0]] = (r[1], r[2])
    n = collections.Counter()
    with open(out, 'w') as o:
        for u, mod, port, s in rows(os.path.join(cut, 'ports.tsv')):
            if u not in blocks: continue
            if u in load.get(s, {}): ps, d = load[s][u], 'in'
            elif drv.get(s, ('',))[0] == u: ps, d = [drv[s][1]], 'out'
            else: n[u, 'unread or tied'] += 1; continue
            for p in ps: o.write(f'{u}\t{d}\t{port}\t{p}\n')
            n[u, d] += 1
    print(dict(n))


def real(times, same=()):
    t = {}                                      # same: the units of one layout, as the four engines: the worst of them, under the first one's name
    for u, d, port, lo, hi, sh, ss in rows(times):
        k = (same[0] if u in same else u, d, port); lo, hi = float(lo), float(hi); sh, ss = (float(v) if abs(float(v)) < 1e6 else None for v in (sh, ss))
        if hi < -1e8 or ss is not None and ss < 0 and abs(ss + hi) < 0.006: continue                  # no arrival, or (as below) no path behind it
        q = (hi, lo) if d == 'in' else (P - hi - ss if ss is not None else None, sh - lo if sh is not None else None)
        if k in t: q = tuple(f(a, b) if None not in (a, b) else (a if b is None else b) for f, a, b in zip((max, min), t[k], q))
        t[k] = q
    return t


def table(times, *blocks):
    t = {}; off = float(os.environ.get('OFF', 0))
    print('unit\tdirection\tpins\tunread or no real time\tsetup as assumed\tpins below 0\tsetup real\tpins below 0\tworst pin\thold as assumed\tpins below 0\thold real\tpins below 0\tworst pin')
    for b in blocks:
        u, p = b.split('='); same = u.split(','); u = same[0]; t = real(times, same)
        for d in ('in', 'out'):
            S, H, none = [], [], 0
            for dd, port, gs, gh, ss, sh in rows(p)[1:]:
                if dd != d: continue
                v = t.get((u, d, port))
                if v is None: none += 1; continue
                gs, gh, ss, sh = map(float, (gs, gh, ss, sh))
                if d == 'in' and ss < 0 and abs(ss + gs + sh - gh) < 0.002: none += 1; continue      # no path behind it: OpenSTA then gives 0 less the arrival as the slack
                if abs(ss) < 1e6 and v[0] is not None: S.append((ss + gs - v[0] - off, ss, port, v[0]))
                if abs(sh) < 1e6 and v[1] is not None: H.append((sh + (v[1] - gh if d == 'in' else v[1] - gh) - off, sh, port, v[1]))
            c = [u, d, len(S), none]
            for X in (S, H): w = min(X); c += [f'{min(x[1] for x in X):.3f}', sum(x[1] < 0 for x in X), f'{w[0]:.3f}', sum(x[0] < 0 for x in X), f'{w[2]} ({w[3]:.3f})']
            print('\t'.join(map(str, c)))


def layout(times, unit, out, off='0.13'):
    off = float(off); same = unit.split(','); unit = same[0]; w = collections.defaultdict(dict)
    for (u, d, port), (a, b) in real(times, same).items():
        if u != unit: continue
        bus = port.split('[')[0] + ('[*]' if '[' in port else ''); c = w[d].setdefault(bus, [a, b])
        if a is not None: c[0] = a if c[0] is None else max(c[0], a)
        if b is not None: c[1] = b if c[1] is None else min(c[1], b)
    with open(out, 'w') as o:
        o.write(f'# {unit}: tools/chip_pin_times.py layout. A bus takes its worst bit. Arrival at inputs, time used behind outputs; {off} ns for the difference to the neighbour\'s clock is in\n')
        for d in ('in', 'out'):
            for n, i, sign in (('max', 0, 1), ('min', 1, -1)):
                # out_min is the time behind the pin, less what hold asks for: the negative of the slack it lacks
                v = {b: (c[i] + off * sign) for b, c in w[d].items() if c[i] is not None}
                o.write(f'set L({d}_{n}_of) {{{" ".join(x for b in sorted(v) for x in (b, f"{v[b]:.2f}"))}}}\n')


if __name__ == '__main__': {'list': lst, 'table': table, 'layout': layout}[sys.argv[1]](*sys.argv[2:])
