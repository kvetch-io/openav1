#!/usr/bin/env python3
"""drc_deck.py <FreePDK45_drc.py of OpenROAD-flow-scripts> <out> <threads> [feol]: the deck as bin/chip_lay.sh uses it (K60-297, docs/chip-layout-itx.md)

Two changes. The rules of the transistor layers, the library's own affair, only on request. And the antenna rules are written anew: the deck connects all ten metals
before it checks the first, so every gate has already reached the transistor that drives it and only a net without any driver in the drawing can fail. While
a chip is made, metal n exists before metal n + 1 does: here each metal is checked with the connections up to itself. Layer 200 + n: a driver
that is not in the drawing (a pin of the block, a memory's output), on metal n."""
import re
import sys

src, out, threads = sys.argv[1:4]
NEW = '''    if ANTENNA:
        deck.info("ANTENNA checks")
        gate = poly & active
        diode = nplus & (active - nwell)
        metals = [metal1, metal2, metal3, metal4, metal5, metal6, metal7, metal8, metal9, metal10]
        vias = [via1, via2, via3, via4, via5, via6, via7, via8, via9]
        outside = {n: deck.polygons(200 + n, 0) for n in (3, 5, 6)}
        for n in range(1, 7):
            deck.clear_connections()
            for a, b in [(gate, poly), (poly, cont), (diode, cont), (cont, metal1)] + [c for k in range(n - 1) for c in ((metals[k], vias[k]), (vias[k], metals[k + 1]))]:
                deck.connect(a, b)
            here = [outside[k] for k in outside if k <= n]
            for k in outside:
                if k <= n:
                    deck.connect(outside[k], metals[k - 1])
            deck.antenna_check(gate, metals[n - 1], 300.0, diode, *here).output(f"METAL{n}_ANTENNA", "metal of one layer to gate area over 300:1 before a diffusion is connected")
'''
s = open(src).read()
s, a = re.subn(r'^    if ANTENNA:\n(?:        .*\n|\s*\n)*', lambda m: NEW + '\n', s, flags=re.M)
s, b = re.subn(r'^FEOL = .*', f'FEOL = {sys.argv[4:] == ["feol"]}', s, flags=re.M)
s, c = re.subn(r'^THREADS = .*', f'THREADS = {threads}', s, flags=re.M)
if (a, b, c) != (1, 1, 1):
    sys.exit(f'drc_deck.py: the deck is not the one it was written for: {a, b, c}')
open(out, 'w').write(s)
