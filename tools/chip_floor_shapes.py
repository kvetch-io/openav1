"""Shapes of the top floorplan's parts (tools/chip_floor.py, K60-297): for every width of a part the height it needs, and a slicing tree of them.

A part needs its area (params.tsv: cells and memories, each at its use) AND its memories must fit into its real width and height: pack() places them, so what it says fits, does. A finished block has the
outline it was laid out in (fixed.tsv: part's layout, block; the outline from synth/chip/lay/<block>.tcl), unturned: rows of cells and pin layers have a direction. Around each part half a channel.
Until 2026-12-31 a tree was cut by areas alone and one factor made room for the channels: only the sum was right (docs/chip-floorplan.md)."""
import math
import os
import re

import numpy as np

SPACE = 2.8                                                   # um between memories and to the edge, as in the finished blocks (lay.tcl: halo)


def outline(area, npins):
    """tools/chip_lay_macros.py's outline of a memory"""
    h = math.ceil(max(5.6 + npins * 0.28, math.sqrt(0.6 * area)) / 1.4 - 1e-6) * 1.4
    return math.ceil(area / h / 0.19 - 1e-6) * 0.19, h


def pack(macros, w):
    """the height a width of w needs for these memories with SPACE around each, by shelves: highest first, each on the first shelf with room; several low ones stand on
    each other in a slot. inf when one is too wide"""
    w -= SPACE; shelves = []                                  # [height, width used, [slot width, height left]...]
    for a, b in sorted(macros, key=lambda m: (-m[1], -m[0])):
        a += SPACE; b += SPACE
        if a > w + 1e-6: return math.inf
        for s in shelves:
            t = next((t for t in s[2] if t[0] >= a - 1e-6 and t[1] >= b - 1e-6), None)
            if t: t[1] -= b; break
            if s[1] + a <= w + 1e-6: s[1] += a; s[2].append([a, s[0] - b]); break
        else: shelves.append([b, a, [[a, 0.0]]])
    return sum(s[0] for s in shelves) + SPACE


def fits(w, h, need, macros):
    """None, or why a part of this width and height does not hold what it has"""
    if w * h < 0.999 * need: return f'{w * h / 1e6:.3f} mm2, needs {need / 1e6:.3f}'
    p = pack(macros, w)
    if p > h + 1e-6 and pack([(b, a) for a, b in macros], h) > w + 1e-6: return f'{w:.0f} x {h:.0f} um: its {len(macros)} memories need {p:.0f} um of height at this width'


def fixed(floor, lay):
    """part's layout -> (w, h) of the finished block"""
    r = {}; p = os.path.join(floor, 'fixed.tsv')
    for l in open(p) if os.path.exists(p) else []:
        if not l.strip() or l[0] == '#': continue
        master, block = l.rstrip('\n').split('\t')[:2]
        m = re.search(r'^set L\(die\) \{([\d.]+) ([\d.]+)\}', open(os.path.join(lay, block + '.tcl')).read(), re.M)
        if not m: raise SystemExit(f'fixed.tsv: {block}.tcl has no outline')
        r[master] = float(m[1]), float(m[2])
    return r


class Shapes:
    """parts: name -> (needed um2, [memory (w, h)...], fixed (w, h) or None); arrays: name in the tree -> its parts, all of one outline; step: um of the widths looked at,
    up to most times the side of a square without waste"""
    def __init__(s, parts, arrays, gap, step, most=1.35):
        s.parts, s.arrays, s.gap, s.step = parts, arrays, gap, step
        s.ideal = sum((math.sqrt(p[0]) + gap) ** 2 if not p[2] else (p[2][0] + gap) * (p[2][1] + gap) for p in (parts[q] for v in arrays.values() for q in v))
        s.n = int(most * math.sqrt(s.ideal) / step) + 1; s.memo = {}; s.leaf = {}
        for k, v in arrays.items():
            c = np.zeros(s.n)
            for q in v: c = np.maximum(c, s.curve(parts[q]))
            s.leaf[k] = c

    def curve(s, part):
        need, macros, fix = part; h = np.full(s.n, np.inf)
        for i in range(1, s.n):
            w = i * s.step - s.gap
            if fix: h[i] = fix[1] + s.gap if w >= fix[0] - 1e-6 else np.inf
            elif w > 0: h[i] = max(need / w, pack(macros, w)) + s.gap
        return np.minimum.accumulate(h)

    def weight(s, t):
        if isinstance(t, str): return sum(s.parts[q][0] if not s.parts[q][2] else s.parts[q][2][0] * s.parts[q][2][1] for q in s.arrays[t.split(':')[0]])
        return s.weight(t[1]) + s.weight(t[2])

    def height(s, t):
        """the curve of a tree"""
        k = repr(t); r = s.memo.get(k)
        if r is not None: return r
        if isinstance(t, str):
            n, _, c = t.partition(':'); c = int(c or 1); r = len(s.arrays[n]) // c * s.leaf[n][np.arange(s.n) // c]
        else:
            a, b = s.height(t[1]), s.height(t[2])
            if t[0] == 'V': r = a + b
            else:                                             # side by side: for each width the split with the lowest higher side. a falls and b rises with the split: next to where they cross
                lo = np.zeros(s.n, int); hi = np.arange(s.n)
                while (lo < hi).any():
                    m = (lo + hi) // 2; q = a[m] <= b[np.arange(s.n) - m]; hi = np.where(q, m, hi); lo = np.where(q, lo, np.minimum(m + 1, hi))
                w = np.arange(s.n); r = np.minimum(np.maximum(a[lo], b[w - lo]), np.maximum(a[np.maximum(lo - 1, 0)], b[w - np.maximum(lo - 1, 0)]))
        if len(s.memo) > 20000: s.memo.clear()
        s.memo[k] = r
        return r

    def place(s, t):
        """(part -> (x, y, w, h) with half a channel around it, side of the square) or None"""
        h = s.height(t); ok = np.nonzero(h <= np.arange(s.n) * s.step)[0]
        if not len(ok): return None
        i = int(ok[0]); box = {}

        def put(t, x, y, i, h):
            if isinstance(t, str):
                n, _, c = t.partition(':'); v = s.arrays[n]; c = int(c or 1); r = len(v) // c; w = i * s.step
                for k, q in enumerate(v): box[q] = (x + k % c * w / c, y + k // c * h / r, w / c, h / r)
                return
            a, b = s.height(t[1]), s.height(t[2]); u, v = s.weight(t[1]), s.weight(t[2])
            if t[0] == 'V':
                spare = h - a[i] - b[i]; g = a[i] + spare * u / (u + v); put(t[1], x, y, i, g); put(t[2], x, y + g, i, h - g); return
            can = [j for j in range(1, i) if a[j] <= h + 1e-6 and b[i - j] <= h + 1e-6]
            j = min(can, key=lambda j: abs(j - i * u / (u + v))); put(t[1], x, y, j, h); put(t[2], x + j * s.step, y, i - j, h)
        put(t, 0.0, 0.0, i, i * s.step)
        return box, i * s.step
