#!/usr/bin/env python3
"""chip_skew.py units <floor directory> <state> <out.tsv>                                               the units' paths and the part of the plan each is in
chip_skew.py pins <floor directory> <state> <cut directory> <groups directory> <out.tsv>               the crossing signals' wires: measured where the crossing was routed in detail, for hold
                                                                                                       and for setup; the others the plan's (metal7 and 8) for setup and none for hold
chip_skew.py table <prefix>                                                                            a line a pair of parts: what its clocks may differ by, and the ends below some values

chip_skew.py bears <prefix> <ns> ...                                                                    for these arrival differences: ends that miss, and what buffers can save

What arrival difference between the parts of the floorplan its crossings bear (docs/chip-floorplan.md, K60-297). bin/chip_skew.sh runs it."""
import collections, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_floor


def rows(p): return [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and not l.startswith('#')]


def units(floor, state, out):
    f = chip_floor.Floor(floor, state)
    with open(out, 'w') as o:
        for r in rows(os.path.join(floor, 'units.tsv')):
            if r[0] in f.of: o.write(f'{r[1]}\t{f.of[r[0]]}\n')


def pins(floor, state, cut, groups, out):
    f = chip_floor.Floor(floor, state); part = lambda u: f.of.get(u, u)
    ends = {r[0]: r[1:3] for r in rows(os.path.join(groups, 'sel.tsv')) if r[0] != 'open'}; ns = dict(rows(os.path.join(groups, 'measured.tsv')))
    wire = {(a, b): t for a, b, t in rows(os.path.join(cut, 'fast-wires.tsv'))}
    real = {(s, *ends[c]): ns[n] for c, n, s, *_ in rows(os.path.join(groups, 'nets.tsv'))[1:]}; k = collections.Counter()
    with open(out, 'w') as o:
        for a, b, s, p in rows(os.path.join(cut, 'pins.tsv')):
            if (s, part(a), part(b)) in real: v = real[s, part(a), part(b)]; lo = hi = v; k['measured'] += 1
            elif (a, b) in wire: lo, hi = '0', wire[a, b]; k['planned'] += 1
            else: k['none'] += 1; continue
            o.write(f'{part(a)}\t{part(b)}\t{s}\t{p}\t{lo}\t{hi}\n')
    print(dict(k))


def table(prefix):
    d = {n: collections.defaultdict(list) for n in ('setup', 'hold')}
    for n in d:
        for a, b, s, *e in rows(f'{prefix}-{n}.tsv'): d[n][a, b].append((float(s), *e))
    print('from\tto\tends\tsetup bears\thold bears\tthe two together\tsetup under 0.3\thold under 0.1\thold under 0.3\tsetup from\tsetup to\thold from\thold to')
    for k in sorted(d['setup'], key=lambda k: min(d['setup'][k])[0]):
        u, h = d['setup'][k], d['hold'][k]; a, b = min(u), min(h) if h else (9, '-', '-')
        print('\t'.join(map(str, (*k, len(u), f'{a[0]:.3f}', f'{b[0]:.3f}', f'{a[0] + b[0]:.3f}', sum(x[0] < .3 for x in u), sum(x[0] < .1 for x in h), sum(x[0] < .3 for x in h), *a[1:], *b[1:]))))


def bears(prefix, *values):
    """For each arrival difference: ends whose setup misses; ends whose hold misses; of these the ones a delay before the end cannot save, because setup at the same end has not enough left
    (the delay counts 0.90 against hold and 1.05 against setup); the small buffers that takes, 0.027 ns each"""
    d = {n: {(a, b, e): float(s) for a, b, s, _, e in rows(f'{prefix}-{n}.tsv')} for n in ('setup', 'hold')}
    print('ns\tsetup misses\tpairs\thold misses\tpairs\tof them not to be saved\tpairs\tbuffers')
    for v in map(float, values):
        u = {k for k, s in d['setup'].items() if s < v}; h = {k: v - s for k, s in d['hold'].items() if s < v}
        bad = {k for k, x in h.items() if k not in u and d['setup'].get(k, 9) - x * 1.05 / 0.9 < v}; n = lambda q: len({k[:2] for k in q})
        print('\t'.join(map(str, (v, len(u), n(u), len(h), n(h), len(bad), n(bad), sum(-int(-x // 0.027) for x in h.values())))))
        if u | bad: print('\t' + '; '.join(f'{a}>{b} {c}' for (a, b), c in collections.Counter(k[:2] for k in u | bad).most_common(14)))


if __name__ == '__main__':
    {'units': units, 'pins': pins, 'table': table, 'bears': bears}[sys.argv[1]](*sys.argv[2:])
