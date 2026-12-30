#!/usr/bin/env python3
"""chip_cross_chains.py <floor directory> <cut directory> <name> [--add]

The worst paths of bin/chip_cross.sh's run with the floorplan's wires (<cut directory>/<name>-paths.txt, <name>-wires.tsv), as the chain of
units each one runs through: slack, clock it needs without any wire, wire, start, end. A path through three parts pays for two
wires; the table of pairs (chip_floor.py plan) cannot show that. One line a chain, the worst path of it.
With --add the chains go into <floor directory>/measured/chains.tsv, where chip_floor.py search counts them; a chain that
is there already keeps the longer need."""
import os
import re
import sys


def rows(p):
    return [l.rstrip('\n').split('\t') for l in open(p) if l.strip() and l[0] != '#']


def main():
    floor, cut, name = sys.argv[1:4]
    where = sorted((('' if u[1] == '.' else u[1] + '.', u[0]) for u in rows(os.path.join(floor, 'units.tsv'))), key=lambda x: -len(x[0]))
    part = {u: r[0] for r in rows(os.path.join(floor, 'cut.tsv')) for u in r[3].split(',')}
    wire = {(a, b): float(v) for a, b, v in rows(os.path.join(cut, f'{name}-wires.tsv'))}
    text = open(os.path.join(cut, f'{name}-paths.txt')).read().split('Startpoint: ')[1:]
    if not text:
        sys.exit(f'{name}-paths.txt: no path')
    best = {}
    for p in text:
        slack = float(re.search(r'(-?[\d.]+)\s+slack', p)[1]); req = float(re.search(r'([\d.]+)\s+data required time', p)[1])
        cells = re.findall(r' [v^] (\S+)/[^\s/]+ \(', p)
        us = [next(u for w, u in where if (c.replace('/', '.') + '.').startswith(w)) for c in cells]
        hop = [(a, b) for a, b in zip(us, us[1:]) if part[a] != part[b]]
        if not hop:
            continue
        ns = sum(wire.get(h, 0.0) for h in hop)
        ch = [part[us[0]]] + [part[b] for a, b in hop]
        # what the clock has to be with no wire at all; the skew is chip_floor.py's to add
        need = float(re.search(r'(-?[\d.]+)\s+data arrival time', p)[1]) - ns + (float(re.search(r'clock clk \(rise edge\)[\s\S]*?([\d.]+)\s+clock clk \(rise edge\)', p)[1]) - req)
        k = ' '.join(ch)
        if k not in best or best[k][0] > slack:
            best[k] = (slack, need, ns, p.split()[0], re.search(r'Endpoint: (\S+)', p)[1])
    print('slack\tneed\twire\tchain\tfrom\tto')
    for k, (s, n, w, a, b) in sorted(best.items(), key=lambda x: x[1][0]):
        print(f'{s:.3f}\t{n:.3f}\t{w:.3f}\t{k}\t{a}\t{b}')
    if '--add' in sys.argv:
        f = os.path.join(floor, 'measured', 'chains.tsv')
        old = {r[1]: float(r[0]) for r in rows(f)} if os.path.exists(f) else {}
        for k, v in best.items():
            old[k] = max(old.get(k, 0.0), v[1])
        with open(f, 'w') as o:
            o.write('# clock needed without wires and skew, ns\tthe parts a path runs through (tools/chip_cross_chains.py)\n')
            for k, v in sorted(old.items(), key=lambda x: -x[1]):
                o.write(f'{v:.3f}\t{k}\n')


if __name__ == '__main__':
    main()
