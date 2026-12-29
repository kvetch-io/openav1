#!/usr/bin/env python3
"""gate_whatif.py [-j N] <perf directory>:<ivf directory>...: what smaller hardware does to the measured frames (docs/gate-census.md, K60-292).
The perf directory has the card counters, recon_<stream>.csv, the other one <stream>.ivf. For every case below: the frames over 5.5 M clocks
(1/60 s at 330 MHz), how many of them are not over today, the worst, the mean; then the streams with a late picture at a head start of
k pictures (tools/head_start.py), those up to 40 Mbit/s first. Bounds from each frame's counters, not a simulation of the queues:
a chain of c clocks makes a frame max(T, c) + its tail; "additive" adds the slower unit's extra clocks as if nothing ran beside it."""
import csv
import glob
import os
import sys
from multiprocessing import Pool
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import head_start as hs
L = 5.5e6


def load(dirs):
    for d in dirs:
        perf, ivf = d.split(':')
        for f in sorted(glob.glob(perf + '/recon_*.csv')):
            c = os.path.basename(f)[6:-4]
            with open(f) as h:
                yield os.path.join(ivf, c + '.ivf'), c, list(csv.DictReader(h))


def g(r, k):
    return float(r.get(k) or 0)


def T(r):
    return g(r, 'T_tile_busy') - g(r, 'P_late')


def own(r):
    return [g(r, f'P_own{i}') for i in range(4)]


def luma(r):
    return g(r, 'M_filt_h_busy')


def chroma(r):
    return g(r, 'M_lb_h_busy')


def pairs(r):
    o = own(r)
    return max(o[0] + o[1], o[2] + o[3])


def wide(r, share):                        # the chroma lane at half width: so much of luma's time more (docs/gate-census.md)
    return T(r) + share * min(luma(r), 2 * chroma(r))


S = {
    'today': T,
    '2 tile engines': lambda r: max(T(r), pairs(r)),
    '2 tile engines, additive': lambda r: T(r) + pairs(r) - max(own(r)),
    'chain 1.80 M, tail 26 k': lambda r: max(T(r), 1.80e6) + 26e3,
    'chain 1.95 M, tail 52 k': lambda r: max(T(r), 1.95e6) + 52e3,
    'chain 2.65 M, tail 60 k': lambda r: max(T(r), 2.65e6) + 60e3,
    'chain 3.30 M, tail 60 k': lambda r: max(T(r), 3.30e6) + 60e3,
    'one lane, floor': lambda r: max(T(r), luma(r) + chroma(r)),
    'one lane, additive': lambda r: T(r) + min(luma(r), chroma(r)),
    'chroma lane half, +10 %': lambda r: wide(r, .10),
    'chroma lane half, +18 %': lambda r: wide(r, .18),
    'the last and chain 1.95 M': lambda r: max(wide(r, .18), 1.95e6) + 52e3,
}


def one(a):
    ivf, c, rows = a
    if not os.path.exists(ivf):
        return None
    ops, coded, shown, fps, size = hs.stream(ivf)
    if len(rows) != coded:
        return None
    return size * 8 / (shown / fps) / 1e6, {k: [hs.need_mhz(ops, [f(r) for r in rows], fps, h) for h in (0, 1, 2, 4)] for k, f in S.items()}


def main():
    a = sys.argv[1:]
    j = int(a[1]) if a[:1] == ['-j'] else 1
    a = a[2:] if a[:1] == ['-j'] else a
    if not a or a[0].startswith('-'):
        sys.exit(__doc__)
    A = list(load(a))
    n = sum(len(r) for _, _, r in A)
    print(f"{len(A)} streams, {n} frames\n{'':26} {'over':>5} {'new':>5} {'worst':>6} {'mean':>6}  M clocks")
    for k, f in S.items():
        v = [(f(r), T(r)) for _, _, rs in A for r in rs]
        print(f"{k:26} {sum(x > L for x, _ in v):5} {sum(x > L >= t for x, t in v):5} {max(v)[0] / 1e6:6.2f} {sum(x for x, _ in v) / n / 1e6:6.2f}")
    with Pool(j) as p:
        R = p.map(one, A, chunksize=4)
    print(f'{sum(r is None for r in R)} streams left out below: no such file, or not as many frames as rows')
    for cap in (40, float('inf')):
        V = [r[1] for r in R if r and r[0] <= cap]
        print(f"\n{len(V)} streams up to {cap} Mbit/s\n{'':26} late at 330 MHz, k = 0 1 2 4    MHz needed, k = 2, 4")
        for k in S:
            print(f'{k:26} ' + ' '.join(f'{sum(v[k][i] > 330 for v in V):5}' for i in range(4)) + ''.join(f'{max(v[k][i] for v in V):8.0f}' for i in (2, 3)))


if __name__ == '__main__':
    main()
