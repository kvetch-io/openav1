#!/usr/bin/env python3
"""chip_top_room.py <dir>: how much of the top's tracks all the signals of the floorplan take (bin/chip_top.sh all, K60-297).

Reads trial.log (the global router's table), wirelength.csv, names.tsv and route.guide of the routed plan: use and overflow a layer, metres in all, and for the signals that must
stay on metal7 and 8 because they are late below, whether they did."""
import collections
import os
import re
import sys

d = sys.argv[1]; log = open(os.path.join(d, 'trial.log')).read()
print('\n'.join(l for l in log.split('\n') if l.startswith('TRIAL') or re.match(r'\S*\[(WARNING|ERROR)', l))[:3000])
i = log.rfind('Final congestion report')
print(log[i:i + 1100].split('\n\n')[0] if i >= 0 else 'no congestion report: the router did not finish')
name = {f[0]: f[1:] for f in (l.rstrip('\n').split('\t') for l in open(os.path.join(d, 'names.tsv'))) if f[0] != 'net'}
use = collections.defaultdict(collections.Counter); cur = None
for l in open(os.path.join(d, 'route.guide')):
    f = l.split()
    if len(f) == 1 and f[0] not in '()': cur = f[0]
    elif len(f) >= 5: x, y, X, Y = map(int, f[:4]); use[cur][f[4]] += max(X - x, Y - y)
tot = collections.Counter()
for n in use: tot.update(use[n])
a = sum(tot.values()) or 1
print('share of the length by the guides: ' + ', '.join(f'{k} {v / a:.1%}' for k, v in sorted(tot.items())))
late = [n for n, f in name.items() if f[1]]
if late:
    low = [n for n in late if sum(v for k, v in use[n].items() if k in ('metal5', 'metal6')) > 0.05 * (sum(use[n].values()) or 1)]
    print(f'{len(late)} signals late on the lower layers; with more than 5 % of their guides on metal5 and 6: {len(low)} {[name[n][0] for n in low[:5]]}')
