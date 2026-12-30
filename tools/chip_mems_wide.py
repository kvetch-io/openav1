#!/usr/bin/env python3
"""chip_mems_wide.py <synthesis directory> <limit>: the arrays that the rule "too few bits for each data pin" (chip_mems -min_ratio) made flip-flops of, and what moved from SRAM to logic (K60-297)

The SRAM area is what the shape model would have given. The logic is an ESTIMATE: a flip-flop for each bit, depth - 1 two-way multiplexers for each bit read. Against two syntheses each (2026-12-29):
pic_flush bq 12.3 thousand um2 estimated, 9.2 measured; cdef_stream sv 11.4 and 12.4 (luma), 12.3 (chroma); itx2d cv 6.5 and 8.7; together 41.5 and 42.6."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'synth', 'chip'))
from sram_lib import shape_model

DFF, MUX, NAND2 = 4.522, 1.862, 0.798        # um2 of DFF_X1, MUX2_X1, NAND2_X1


def rows(f, take):
    t = [l.rstrip('\n').split('\t') for l in open(f)] if os.path.exists(f) else [[]]
    return [r for r in (dict(zip(t[0], x)) for x in t[1:]) if take(r)]


def main():
    d, limit = sys.argv[1:3]; got = rows(d + '/mems_wide.tsv', lambda r: True) + rows(d + '/mems.tsv', lambda r: r['kind'] == 'flops-wide')
    text, bits, sram, logic = '', 0, 0.0, 0.0
    for r in got:
        w, n, reads = int(r['width']), int(r['depth']), r['ports'].count('R')
        a, b = shape_model(w, n, r['ports'], 0.30)[2], w * n * DFF + reads * (n - 1) * w * MUX
        bits += w * n; sram += a; logic += b; text += f"; {r['module']} {r['memid']} {w}x{n}, {r['ports'].strip()}: SRAM {a:.0f}, logic {b:.0f} um2"
    print(f"min_bits_per_pin {limit}: {len(got)} arrays of {bits} bits to flip-flops; SRAM saved {sram:.0f} um2 (shape model), logic added about {logic:.0f} um2 = {logic / NAND2:.0f} NAND2 (estimate){text}")


main()
