#!/usr/bin/env python3
"""unit_chart.py <unit_probe.txt> <out.png> --title ".." [--mhz 330] [--from CLOCK --to CLOCK] [--cols 1200]
What each unit of the decoder does over time in one frame, one row a unit, from tb/unit_probe.sv (UNIT_PROBE=1, 256-clock
windows). The shade is the share of the column's clocks in which the unit worked; what "worked" means is beside each signal there.
The percentage at the right is the same share over the frame, from the first tile to the last write."""
import argparse
import matplotlib; matplotlib.use('Agg')
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.colors import LinearSegmentedColormap

ap = argparse.ArgumentParser(description=__doc__); ap.add_argument('probe'); ap.add_argument('out'); ap.add_argument('--title', default='')
ap.add_argument('--mhz', type=float, default=330); ap.add_argument('--cols', type=int, default=1200)
ap.add_argument('--from', dest='lo', type=int); ap.add_argument('--to', dest='hi', type=int); a = ap.parse_args()
L = open(a.probe).read().split('\n'); TE = int(L[0].split()[2]); D = np.array([list(map(int, l.split())) for l in L[1:] if l.count(' ') == TE + 16], dtype=np.int64)
t, sym, c = D[:, 0], D[:, 1:1 + TE], D[:, 1 + TE:]
on = np.nonzero(c[:, 15] | c[:, 0] | c[:, 13])[0]            # the picture open, a tile, or the flush still writing
cut = np.nonzero(np.diff(on) > 40)[0]                         # frames lie apart: the last stretch
on = on[cut[-1] + 1:] if len(cut) else on
i0, i1 = on[0], on[-1] + 1
if a.lo is not None: i0 = i0 + a.lo // 256
if a.hi is not None: i1 = min(i1, on[0] + a.hi // 256)
S = lambda x: x[i0:i1] / 256
rows = [('Reading the bitstream', [(f'Engine {e + 1}', S(sym[:, e])) for e in range(TE)]),
        ('Predicting', [('Reference data arriving', S(c[:, 6])), ('Motion filter, brightness', S(c[:, 8])), ('Motion filter, color', S(c[:, 9])), ('Intra prediction', S(c[:, 2]))]),
        ('Correcting', [('Inverse transform', S(c[:, 4])), ('Adding the correction', S(c[:, 3]))]),
        ('Filtering (brightness)', [('Deblocking', S(c[:, 10])), ('CDEF', S(c[:, 11])), ('Restoration', S(c[:, 12]))]),
        ('Finished picture', [('Writing to memory', S(c[:, 13]))])]
n = i1 - i0; ms = n * 256 / a.mhz / 1e3; cols = min(a.cols, n); edge = np.linspace(0, n, cols + 1).astype(int)
cm = LinearSegmentedColormap.from_list('seq', ['#191919', '#0e3d7e', '#1b64be', '#338ced', '#84b9f3', '#cce3fd'])
ink, dim, bg = '#efefef', '#9c9c9c', '#191919'
plt.rcParams.update({'font.family': 'DejaVu Sans', 'text.color': ink, 'axes.edgecolor': '#474747', 'xtick.color': dim})
fig, ax = plt.subplots(figsize=(15, 8.2), dpi=130, facecolor=bg); ax.set_facecolor(bg); fig.subplots_adjust(left=.205, right=.925, top=.86, bottom=.125)
y = 0; tot = n
for g, rr in rows:
    ax.text(-.262 * tot, y + .1, g, fontsize=11.5, fontweight='bold', va='center'); y += .82
    for name, v in rr:
        cs = np.concatenate([[0], np.cumsum(v)]); m = (cs[edge[1:]] - cs[edge[:-1]]) / np.maximum(1, np.diff(edge))
        im = ax.imshow(m[None, :], aspect='auto', cmap=cm, vmin=0, vmax=1, extent=(0, tot, y + .42, y - .42), interpolation='nearest')
        ax.text(-.012 * tot, y, name, ha='right', va='center', fontsize=11); ax.text(1.01 * tot, y, f'{100 * v.mean():.0f} %', va='center', fontsize=11, color=dim); y += 1
    y += .35
ax.set_xlim(0, tot); ax.set_ylim(y - .5, -.45); ax.set_yticks([])
for s in ('left', 'right', 'top'): ax.spines[s].set_visible(False)
step = next(s for s in (.05, .1, .25, .5, 1, 2, 5) if ms / s <= 10); tk = np.arange(0, ms + 1e-9, step); ax.set_xticks(tk / ms * tot); ax.set_xticklabels([f'{x:g} ms' for x in tk])
ax.text(1.01 * tot, -.2, 'busy', fontsize=10, color=dim, va='center')
fig.text(.012, .955, a.title, fontsize=17, fontweight='bold'); fig.text(.012, .912, f'One picture, {n * 256 / 1e6:.2f} million clocks = {ms:.1f} ms at {a.mhz:g} MHz (4K60 allows {1000 / 60:.1f} ms a picture). Simulated.', fontsize=11.5, color=dim)
cb = fig.add_axes([.205, .035, .2, .018]); fig.colorbar(im, cax=cb, orientation='horizontal', ticks=[0, .5, 1]); cb.set_xticklabels(['idle', 'half the time', 'working all the time']); cb.tick_params(labelsize=9.5, length=0)
fig.savefig(a.out, facecolor=bg)
print(f'{n * 256} clocks, {cols} columns of {n / cols * 256:.0f} clocks'); [print(f'{name:28} {100 * v.mean():5.1f} %') for g, rr in rows for name, v in rr]
