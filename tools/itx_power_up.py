#!/usr/bin/env python3
"""itx_power_up.py: itx2d's inputs for the power-up question (K60-297, docs/chip-layout-itx.md), in the format of tools/chip_power_rec.py, outputs 0 (to be filled in by the RTL)

Every case starts with the block switched off and on ("0 0 0"), three clocks of reset, then ONE transform as recon_top gives it: clear, coefficients, start, and every row of the residual read.
Its outputs being known and right with everything else unknown says that they do not depend on the power-up state, nor on any transform before. Cases: every size with
every type it has hardware for x bit depth 8, 10 x half of the store x (only (0, 0); row 0 only; a few anywhere; all), and lossless 4x4."""
import random
import sys

IN = [('rst', 1), ('coef_clr', 1), ('coef_we', 1), ('coef_addr', 10), ('coef_data', 20), ('coef_buf', 1), ('res_buf', 1), ('start', 1), ('tx_sz', 5), ('tx_type', 4),
      ('bit_depth', 4), ('lossless', 1), ('res_re', 1), ('res_row', 6), ('res_off', 8), ('res_flip', 1), ('res_tw', 7)]
SIZE = [(4, 4), (8, 8), (16, 16), (32, 32), (64, 64), (4, 8), (8, 4), (8, 16), (16, 8), (16, 32), (32, 16), (32, 64), (64, 32), (4, 16), (16, 4), (8, 32), (32, 8), (16, 64), (64, 16)]


def line(n=1, **k):
    v = 0
    for name, w in IN:
        v = v << w | (k.pop(name, 0) & ((1 << w) - 1))
    assert not k, k
    print(f'{v:x} 0 {n}')


def main():
    rnd = random.Random(1); cases = 0
    for sz, (w, h) in enumerate(SIZE):
        types = [0] if max(w, h) == 64 else [0, 9] if max(w, h) == 32 else range(16)
        for ty, ll in [(t, 0) for t in types] + ([(0, 1)] if sz == 0 else []):
            for bd in (8, 10):
                for half in (0, 1):
                    for kind in ('dc', 'row', 'few', 'all'):
                        cw, ch = min(w, 32), min(h, 32); lim = 1 << (bd + 7); c = lambda: rnd.randint(-lim, lim - 1) // rnd.choice((1, 16, 256))
                        at = {'dc': [(0, 0)], 'row': [(0, j) for j in range(cw)], 'few': [(rnd.randrange(ch), rnd.randrange(cw)) for _ in range(5)], 'all': [(i, j) for i in range(ch) for j in range(cw)]}[kind]
                        print('0 0 0'); base = dict(tx_sz=sz, tx_type=ty, bit_depth=bd, lossless=ll, coef_buf=half, res_buf=half, res_tw=w)
                        line(3, rst=1); line(2); line(coef_clr=1, **base)
                        for i, j in at:
                            line(coef_we=1, coef_addr=i * 32 + j, coef_data=c(), **base)
                        line(start=1, **base); line(240, **base); flip = rnd.randrange(2); o0 = -rnd.choice((0, 4, 8, 12))
                        for r in range(h):
                            for o in range(o0, w, 16):
                                line(res_re=1, res_row=r, res_off=o, res_flip=flip, **base)
                        line(3, **base); cases += 1
    print(f'{cases} power-ups', file=sys.stderr)


main()
