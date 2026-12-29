#!/usr/bin/env python3
"""fi_near_end.py: rtl/ipred.sv's near_end for filter-intra blocks up to 16 wide holds a term, fe_v && fe_b, that changes nothing (K60-274, fault
nearlyfi: docs/key-frames.md). A filter-intra block's clocks depend on its size alone, so a replay of the state S_FI's counters for each of the 12
sizes covers every case. Each block's length is held against tools/recon_whatif.py's rule, which the unit bench holds the RTL to.
This is a copy of the counters, not the RTL: whoever changes S_FI changes it here too. Exit 1 if the term matters or a length is off."""
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
import recon_whatif as rw


def replay(w, h):
    rm1 = h // 2 - 1; cm1 = w // 4 - 1                         # fi_rm1, fi_cm1
    r = c = sr = sc = done = fe_r = fe_b = 0; iss = True; hold = False; fq = None; near = None; differs = 0
    for t in range(1000):
        fe_v = fe_r < done
        stored = done > rm1 or fq == (rm1, cm1)                # every patch is in the store or on its way
        rule = stored and (fe_r == rm1 or (fe_v and fe_b == 1 and fe_r + 1 == rm1))
        differs += rule != (stored and (fe_r == rm1 or fe_r + 1 == rm1))
        if rule and near is None: near = t
        if fe_v and fe_b and fe_r == rm1: return t, t - near, differs
        dend = r == 0 or c == cm1
        nr, nc = (r - 1, c + 1) if not dend else (sr + 1, sc) if sr != rm1 else (sr, sc + 1)
        nhold = dend and ((nr == r and nc == c + 1) or (nr == r + 1 and nc in (c, c + 1)))
        if fq and fq[1] == cm1: done += 1
        fq = None; go = iss and not hold; hold = False
        if go:
            fq = (r, c); hold = nhold; iss = not (r == rm1 and c == cm1)
            if dend: sr, sc = nr, nc
            r, c = nr, nc
        if fe_v: fe_r += fe_b; fe_b ^= 1
    sys.exit(f"{w}x{h}: the replay does not end")


bad = 0
for w in (4, 8, 16):
    for h in (4, 8, 16, 32):
        n, ahead, differs = replay(w, h); rule = int(rw.fi_diag_clocks(w, h))
        print(f"{w}x{h}: {n} clocks (rule {rule}), near_end {ahead} clocks before the last row, the term matters in {differs}")
        bad += n != rule or differs != 0 or ahead > 3
print("%Error: the claim does not hold" if bad else "OK: {sizes: 12, term_matters: 0}"); sys.exit(bad != 0)
