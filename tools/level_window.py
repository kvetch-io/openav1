#!/usr/bin/env python3
"""coef_rd's level map holds 128 levels, not the block's 1,024 (K60-292). With every scan table of the specification, the class that uses it
and every number of coefficients: does a context's neighbour ever find the level of another position in its place? Exit 1 if so.

    python tools/level_window.py            # the places as in rtl/coef_rd.sv (lwa)
    python tools/level_window.py --plant    # with half the diagonals and a quarter of the rows: must find errors in each class

A level is stored after the contexts of the coefficient behind it are read, as in the RTL's fast path: the coefficient in flight counts as
absent (the RTL adds its level by itself, and reads its place as 0). The RTL compares every read with a whole map in simulation as well."""
import re
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'tb'))
import av1_tables as T
plant = sys.argv[1:] == ['--plant']
if sys.argv[1:] and not plant:
    sys.exit(__doc__)
D, L = (1, 1) if plant else (3, 7)
# class: its scan tables, neighbours (Sig_Ref_Diff_Offset; the range contexts use the first three), place
C = {'2D': ('Default', [(0, 1), (1, 0), (1, 1), (0, 2), (2, 0)], lambda r, c: ((r + c) & D) << 5 | r & 31),
     'V': ('Mrow', [(0, 1), (1, 0), (2, 0), (3, 0), (4, 0)], lambda r, c: (r & L) << 4 | c & 15),
     'H': ('Mcol', [(0, 1), (1, 0), (0, 2), (0, 3), (0, 4)], lambda r, c: (c & L) << 4 | r & 15)}
total = 0
for k, (kind, near, place) in C.items():
    tables = [n for n in dir(T) if re.fullmatch(kind + r'_Scan_\d+x\d+', n)]
    reads = bad = 0; outside = [0] * 5; found = [0] * 5
    for n in tables:
        w, h = map(int, re.findall(r'\d+', n))
        s = getattr(T, n)
        assert sorted(s) == list(range(w * h)) and (k == '2D' or max(w, h) <= 16), n
        at = {p: i for i, p in enumerate(s)}
        for eob in range(1, w * h + 1):
            window = {}                                          # place -> the position whose level it holds
            for i in range(eob - 1, -1, -1):
                r, c = divmod(s[i], w)
                for i5, (dr, dc) in enumerate(near):
                    if r + dr >= h or c + dc >= w:               # the RTL takes 0 (nb_ok): would the place say so too?
                        outside[i5] += 1; found[i5] += place(r + dr, c + dc) in window
                    else:
                        p = (r + dr) * w + c + dc
                        if at[p] == i + 1:
                            continue                             # in flight
                        reads += 1
                        bad += window.get(place(r + dr, c + dc)) != (p if at[p] < eob else None)
                if i + 1 < eob:                                   # now the one in flight is stored
                    q = s[i + 1]
                    window[place(q // w, q % w)] = q
    print(f'{k}: {len(tables)} scan tables, {reads} neighbours read, {bad} find another level than their own')
    print(f'    outside the block, by neighbour: {outside}, of them with a level in their place: {found}')
    total += bad
    if plant and not bad:
        sys.exit(f'level_window: the planted window of class {k} has no error')
if plant:
    print('OK: errors in every class')
sys.exit(total > 0 and not plant)
