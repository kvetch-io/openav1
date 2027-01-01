#!/usr/bin/env python3
"""chip_top_room.py <dir>: how much of the top's tracks all the signals of the floorplan take (bin/chip_top.sh all, K60-297).

Reads trial.log (the global router's table), wirelength.csv, names.tsv and route.guide of the routed plan: use and overflow a layer, metres in all, and for the signals that must
stay on metal7 and 8 because they are late below, whether they did."""
import collections
import os
import re
import sys

d = sys.argv[1]; log = open(os.path.join(d, 'trial.log')).read()
print('\n'.join(l for l in log.split('\n') if l.startswith('TRIAL') or re.match(r'\S*\[(WARNING|ERROR)', l) and 'ORD-2011' not in l)[:3000])
i = log.rfind('Final congestion report')
print(log[i:i + 1100].split('\n\n')[0] if i >= 0 else 'no congestion report: the router did not finish')
box = {}
for p in os.listdir(os.path.join(d, '..', 'floor')):
    if re.fullmatch(r'plan-[a-z0-9]+\.tsv', p) and not p.endswith(('-slow.tsv', '-fast.tsv')):
        for l in open(os.path.join(d, '..', 'floor', p)).read().split('\n')[1:]:
            f = l.split('\t')
            if len(f) > 5: box[f[0]] = tuple(map(float, f[2:6]))
over = collections.Counter(); cells = 0
rpt = os.path.join(d, 'congestion.rpt')               # the router writes it only when a cell is over
for b in (open(rpt).read() if os.path.exists(rpt) else '').split('violation type: ')[1:]:
    q = re.search(r'overflow:(\d+)\s+bbox = \(([\d.]+), ([\d.]+)\)', b)
    if q:
        x, y = float(q[2]), float(q[3]); cells += 1
        over[b.split()[0].lower(), next((n for n, (a, c, w, h) in box.items() if a <= x <= a + w and c <= y <= c + h), 'channels')] += int(q[1])
print(f'{cells} router cells over their tracks, by the part they lie in: ' + ', '.join(f'{p} {k} {v}' for (k, p), v in over.most_common(10)))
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
if os.path.exists(os.path.join(d, 'first.guide')):
    late = sum(bool(f[1]) for f in name.values()); k = log.find('Final congestion report'); t = [l for l in log[k:].split('\n') if l.startswith(('metal7', 'metal8'))][:2]
    print(f'{late} signals late on the lower layers, routed first and alone on metal7 and 8:'); print('\n'.join(t))
