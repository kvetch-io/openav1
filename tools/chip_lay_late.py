#!/usr/bin/env python3
"""chip_lay_late.py <late.txt>: what the late paths of a placed or routed block are made of (K60-297): wire, buffers, gates; where they start; which nets most of them share

late.txt: OpenSTA's report_checks with slew, cap, input, fanout and net (bin/chip_lay.sh --stages late)."""
import collections
import re
import sys

ROW = re.compile(r'^\s*(?:(\d+)\s+[\d.]+\s+)?([\d.]+)\s+(-?[\d.]+)\s+([\d.]+) [v^] (\S+)/([\w\[\]]+) \((\w+)\)')
start = collections.Counter(); net = collections.Counter(); cost = collections.defaultdict(float); n = 0; wire = buf = gate = need = 0.0; nb = []; solo = collections.Counter()
for p in re.split(r'^Startpoint: ', open(sys.argv[1]).read(), flags=re.M)[1:]:
    m = re.search(r'(-[\d.]+)\s+slack \(VIOLATED\)', p)
    if not m: continue
    n += 1; late = -float(m[1]); need += late; w = b = g = 0.0; k = 0; first = last = None; seen = False; lines = p.split('\n')
    for i, l in enumerate(lines):
        if 'data arrival time' in l: break
        r = ROW.match(l)
        if not r: continue
        d, inst, cell = float(r[3]), r[5], r[7]
        if r[1] is None and r[6] not in ('Z', 'ZN', 'Q', 'QN', 'CO', 'S') or cell.startswith('MUX') and r[6] == 'S':
            if seen: w += d; net[last] += 1; cost[last] += d
        else:
            seen = True
            if cell.startswith(('BUF', 'CLKBUF')): b += d; k += 1
            else: g += d
            q = re.match(r'\s+(\S+) \(net\)', lines[i + 1]) if i + 1 < len(lines) else None
            if q: last = q[1]; first = first or q[1]
    wire += w; buf += b; gate += g; nb.append(k); start[re.sub(r'\[\d+\]', '', first or p.split()[0])] += 1
    solo['wire alone' if w > late and b <= late else 'buffers alone' if b > late and w <= late else 'either' if w > late else 'neither alone'] += 1
if not n: sys.exit('no late path')
print(f'{n} late ends, {need / n:.3f} ns late on average; a path has {wire / n:.2f} ns of wire, {buf / n:.2f} ns in {sum(nb) / n:.1f} buffers, {gate / n:.2f} ns in gates')
print('more than what is missing is in:', ', '.join(f'{k} {v}' for k, v in solo.most_common()))
print('start:', ', '.join(f'{k} {v}' for k, v in start.most_common(8)))
for k, v in sorted(cost.items(), key=lambda q: -q[1])[:12]: print(f'  net {k}: on {net[k]} paths, {v / net[k]:.3f} ns of wire each')
