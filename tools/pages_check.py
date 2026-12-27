#!/usr/bin/env python3
"""pages_check.py: tb/axi_mem.py's Pages against a dict, random operations (the bench memory's store, K60-272). Exits non-zero on a difference."""
import os
import random
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tb"))
from axi_mem import Pages                                    # noqa: E402

for seed in range(20):
    rng, p, d = random.Random(seed), Pages(), {}
    base = 0x7F_F000_0000 + rng.randrange(1 << 20)
    seen = [0, 0]
    for _ in range(4000):
        a, k = base + rng.randrange(3 * Pages.N), rng.randrange(7)
        if k == 0:
            v = bytes(rng.randrange(256) for _ in range(rng.choice((1, 64, 300, Pages.N + 9)) if rng.random() < .1 else 8))
            p.put(a, v)
            d.update({a + i: x for i, x in enumerate(v)})
        elif k == 1:
            p[a] = d[a] = rng.randrange(256)
        elif k == 2:
            w = {a + i: rng.randrange(256) for i in range(64) if rng.random() < .8}
            p.update(w)
            d.update(w)
        elif k == 3:
            assert (a in p) == (a in d) and p.get(a) == d.get(a) and p.get(a, 0x5A) == d.get(a, 0x5A)
        elif k == 4:
            try:
                assert p[a] == d[a]
            except KeyError:
                assert a not in d and a not in p
        elif k == 5:
            a &= ~63
            want = int.from_bytes(bytes(d[a + i] for i in range(64)), "little") if all(a + i in d for i in range(64)) else None
            seen[want is None] += 1
            assert p.take(a, 64) == want
        elif rng.random() < .002:
            p.clear()
            d.clear()
    assert len(p) == len(d) and all(p[a] == v for a, v in d.items()) and min(seen) > 0, seed
print("pages_check: Pages and a dict agree, 20 seeds")
