#!/usr/bin/env python3
"""chip_floor_pins.py <out.tsv.gz> <block>=<its finished DEF>...   Where the finished blocks have their pins, for the top floorplan (K60-297): block, pin, x, y (um, of the outline's lower left
corner), edge (L R B T). A pin sits on the edge it is nearest to. tools/chip_floor_trial.py turns them with the block."""
import gzip, re, sys

out = []
for a in sys.argv[2:]:
    block, path = a.split('='); t = open(path).read(); unit = int(re.search(r'^UNITS DISTANCE MICRONS (\d+)', t, re.M)[1])
    W, H = (int(v) / unit for v in re.search(r'^DIEAREA \( 0 0 \) \( (\d+) (\d+) \)', t, re.M).groups()); n = 0
    for l in re.search(r'^PINS \d+ ;\n(.*?)^END PINS', t, re.S | re.M)[1].split(';\n'):
        m = re.match(r'\s*- (\S+) \+ NET', l)
        if not m or '+ SPECIAL' in l or '+ USE POWER' in l or '+ USE GROUND' in l: continue
        q = re.search(r'\+ (?:PLACED|FIXED|FIRM) \( (\d+) (\d+) \)', l)
        if not q: raise SystemExit(f'{block}: pin {m[1]} has no place')
        x, y = int(q[1]) / unit, int(q[2]) / unit; d = {'L': x, 'R': W - x, 'B': y, 'T': H - y}; k = min(d, key=d.get)
        if d[k] > 2: raise SystemExit(f'{block}: pin {m[1]} at {x} {y} is on no edge')
        out.append(f'{block}\t{m[1]}\t{x:.3f}\t{y:.3f}\t{k}\n'); n += 1
    print(f'{block}: {n} pins, outline {W} x {H} um')
with gzip.GzipFile(sys.argv[1], 'wb', mtime=0) as o: o.write(''.join(out).encode())
