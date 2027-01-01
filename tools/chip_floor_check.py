#!/usr/bin/env python3
"""tools/chip_floor_shapes.py on small cases with known answers and planted faults, then the plan in synth/chip/floor: every part holds what it has (K60-297)."""
import re, math, os, random, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import chip_floor as F, chip_floor_shapes as S

assert abs(S.pack([(100, 50)] * 4, 208.4) - (2 * 50 + 3 * 2.8)) < 1e-6 and abs(S.pack([(100, 50)] * 4, 1000) - 55.6) < 1e-6
assert S.pack([(100, 50)], 105) == math.inf                                   # 100 and twice 2.8 are 105.6
assert abs(S.pack([(100, 100), (100, 40), (100, 40)], 208.4) - 105.6) < 1e-6  # two low ones on each other beside the high one
assert 'needs' in S.fits(100, 100, 10100, []) and S.fits(100, 101.1, 10100, []) is None
assert 'memories need' in S.fits(50, 1000, 40000, [(100, 60)])                # planted: area enough, too narrow for its memory
assert S.fits(120, 1000, 40000, [(100, 60)]) is None
rnd = random.Random(1)                                                        # what pack() says fits does: the memories of the plan's kind, area below it, never above
for _ in range(200):
    m = [(rnd.uniform(40, 300), rnd.uniform(40, 200)) for _ in range(rnd.randint(1, 30))]; w = rnd.uniform(320, 1500); assert S.pack(m, w) * w >= sum((a + 2.8) * (b + 2.8) for a, b in m)
P = {'a': (4e4, [], None), 'b': (4e4, [], (100.0, 400.0)), 'c0': (1e4, [], None), 'c1': (2e4, [], None)}
s = S.Shapes(P, {'a': ['a'], 'b': ['b'], 'c': ['c0', 'c1']}, 20, 5, 3)
for t in (['H', 'a', ['V', 'b', 'c:2']], ['V', ['H', 'b', 'a'], 'c:1'], ['H', ['H', 'c:1', 'b'], 'a']):
    box, side = s.place(t); assert set(box) == set(P); l = list(box.items())
    for n, (x, y, w, h) in l:
        assert x >= -1e-6 and y >= -1e-6 and x + w <= side + 1e-6 and y + h <= side + 1e-6
        fix = P[n][2]; assert (w - 20 >= fix[0] - 1e-6 and h - 20 >= fix[1] - 1e-6) if fix else (w - 20) * (h - 20) >= P[n][0] - 1, (n, w, h)
    for i, (n, a) in enumerate(l):
        for m, b in l[i + 1:]: assert min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]) < 1e-6 or min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]) < 1e-6, (n, m)
    assert box['c0'][2:] == box['c1'][2:]
# the plan there is, and the same with one part planted too small
d = os.path.join(F.ROOT, 'synth', 'chip', 'floor'); f = F.Floor(d, 'now'); box = {r[0]: list(map(float, r[2:6])) for r in F.rows(os.path.join(d, 'plan-now.tsv'))[1:]}
bad = f.misfits(box); assert not bad, 'synth/chip/floor/plan-now.tsv: ' + '; '.join(bad)
for p in sorted(os.listdir(d)):                                               # the plans of states to come
    m = re.match(r'plan-(\w+)\.tsv$', p)
    if m and m[1] != 'now': b = F.Floor(d, m[1]).misfits({r[0]: list(map(float, r[2:6])) for r in F.rows(os.path.join(d, p))[1:]}); assert not b, f'{p}: ' + '; '.join(b)
for n, k, by in (('ysr', 2, 0.6), ('miu', 3, 0.75), ('ts0', 2, 0.99), ('rs', 2, 0.9)):
    q = {m: list(b) for m, b in box.items()}; q[n][k] *= by; assert any(n in b for b in f.misfits(q)), f'planted {n} not found'
q = {m: list(b) for m, b in box.items()}; q['itx'][0] = q['mc'][0]; q['itx'][1] = q['mc'][1]; assert any('over' in b for b in f.misfits(q))
# the strips of the top's registers: each has its channel, and one between parts that are no neighbours is told
f = F.Floor(d, 'now'); q = [p for p in f.parts.values() if p.between]
assert q and f.layout(f.read_tree(), 40) and not any(p.stray for p in q), 'a strip without a channel'
q[0].between = ['ts0', 'hst']; f.layout(f.read_tree(), 40); assert q[0].stray, 'a strip between two parts that are not neighbours was not found'
print('chip_floor: ok')
