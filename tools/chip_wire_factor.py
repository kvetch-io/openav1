#!/usr/bin/env python3
"""chip_wire_factor.py <layout>/wf_synth.tsv <layout>/wf_final.tsv [...]   how much longer a finished block's paths are than the same ends' before layout (synth/chip/lay/wire_factor.tcl)

An end is a register's or memory's pin inside the block; its worst path from a register or memory. Both with an ideal clock and without derates. Ends are matched by name; only those of 1 ns and more
before layout count, short paths hardly matter."""
import sys


def q(x, p): return x[min(len(x) - 1, int(p * len(x)))]


print('block\tends\tlongest before\tlongest after\tof the longest\tmedian\t95 %\tthe longest 200 ends: median\tmost')
for a, b in zip(sys.argv[1::2], sys.argv[2::2]):
    s, f = ({k: float(v) for k, v in (l.split() for l in open(p))} for p in (a, b))
    r = sorted((f[k] / s[k], k) for k in s if k in f and s[k] >= 1.0)
    top = sorted(f[k] / s[k] for k in sorted((k for k in s if k in f), key=lambda k: -f[k])[:200]); v = [x[0] for x in r]
    print(a.split('/')[-2], len(r), f'{max(s.values()):.3f}', f'{max(f.values()):.3f}', f'{max(f.values()) / max(s.values()):.2f}', *(f'{x:.2f}' for x in ((q(v, .5), q(v, .95)) if v else (0, 0))), f'{q(top, .5):.2f}', f'{top[-1]:.2f}', sep='\t')
