#!/usr/bin/env python3
"""What KLayout's design rules still find on a routed block, turned into a list of repairs for the stage mend of synth/chip/lay/lay.tcl (K60-297).

  tools/chip_lay_mend.py <out dir> <block>      reads drc_klayout.lyrdb, limits.txt, ends_routed_hold.txt, <block>.def, cells.lef and macros.lef; writes <out dir>/mend.txt

Two kinds are known, both things OpenROAD's own checks pass:
  METALn.1        two pieces of one wire meet at a corner with neither carried on by half its width, so only their corner halves overlap. Mended with a square of the
                  wire's width on the corner:                        corner <net> <layer> <x> <y>
  METALn_ANTENNA  the metal of one layer that hangs on a gate before a diffusion is connected. OpenROAD counts every piece of that layer alone, KLayout all pieces that are
                  joined below or in it (the stricter reading). Mended with a diode at the pin whose gate it is:  diode <net> <instance> <pin>
  marks inside a power grid's via  a strap that covers a sliver of a memory's supply gets a via narrower than its layer allows (tile_syntax: 0.02 um, 74 of them on one strap).
                  Mended by taking these vias out; stage mend stops if the grid is not whole without them:  via <name>
And from limits.txt, the limits on extracted wires:
  max capacitance an output whose wire came out longer than the repair took it for: the next size of its cell, near its place:  size <instance> <cell>
And from ends_routed_hold.txt, the ends whose data comes too early by the extracted wires: small buffers before the end, one up to 0.015 ns, one more for each 0.02 ns after that:
                  delay <pin or port> <how many>
A mark that a cell of the library shows by itself, with nothing around it, is not of this layout: those of synth/chip/lay/library_marks.tsv (cell, rule, place in the cell; written by
synth/chip/lay/library_marks.sh from every cell alone) are named and passed over. Any other mark KLayout files under a library cell may come from what lies over it, and is an error.
Anything else, or a mark whose net is not found, ends with an error: nothing is left out silently."""
import math, os, re, sys

PLACE = {}            # lower left corners of the instances, um
WIDTH = {1: .07, 2: .07, 3: .07, 4: .14, 5: .14, 6: .14}

def pins(text):
    """gate area of every pin of a LEF"""
    r = {}
    for m in re.finditer(r'^MACRO (\S+)\n(.*?)^END \1$', text, re.S | re.M):
        for p in re.finditer(r'^\s+PIN (\S+)\n(.*?)^\s+END \1$', m[2], re.S | re.M):
            g = re.search(r'ANTENNAGATEAREA ([\d.]+)', p[2])
            if g: r[m[1], p[1]] = float(g[1])
    return r

def wires(path):
    """(net, ends, [(layer, x0, y0, x1, y1)]) of every net of a DEF, in um; masters of the instances first"""
    unit = 2000; part = None; buf = []; master = {}
    for l in open(path):
        if l.startswith('UNITS'): unit = int(l.split()[3])
        elif l.startswith('COMPONENTS'): part = 'c'
        elif l.startswith('NETS'): part = 'n'; yield master, None, None
        elif l.startswith('END '): part = None
        elif part == 'c':
            m = re.match(r'\s*- (\S+) (\S+)', l)
            if m: master[m[1]] = m[2]
            m = m and re.search(r'(?:PLACED|FIXED) \( (\S+) (\S+) \)', l)
            if m: PLACE[re.match(r'\s*- (\S+)', l)[1]] = (int(m[1]) / unit, int(m[2]) / unit)
        elif part == 'n':
            buf.append(l)
            if l.rstrip().endswith(';'): yield net(' '.join(buf), unit); buf = []

def net(t, unit):
    head, _, body = t.partition('ROUTED'); seg = []
    name = re.match(r'\s*- (\S+)', head)[1]; ends = re.findall(r'\( (\S+) (\S+) \)', head)
    for path in re.split(r'\sNEW\s', body):
        m = re.match(r'\s*metal(\d+)', path)
        if not m: continue
        k = int(m[1]); x = y = None
        for q in re.finditer(r'\(\s*(\S+)\s+(\S+)(?:\s+\d+)?\s*\)|\bvia(\d+)_\S+', re.sub(r'RECT\s*\([^)]*\)', '', path[m.end():])):
            if q[3]:
                v = int(q[3]); k = v + 1 if k == v else v
                if x is not None: seg += [(v, x, y, x, y), (v + 1, x, y, x, y)]     # a via's own metal
                continue
            a = x if q[1] == '*' else int(q[1]) / unit; b = y if q[2] == '*' else int(q[2]) / unit
            if x is not None: seg.append((k, x, y, a, b))
            x, y = a, b
    return name, ends, seg

def slivers(text):
    """the power grid's vias with marks of their own, by name; only those whose metal is narrower than the thinnest wire (sizes in the name, 1/2000 um)"""
    r = set(re.findall(r'<cell>VIA_(\S+?)</cell>', ''.join(re.findall(r'<item>.*?</item>', text, re.S))))
    for v in r:
        m = re.match(r'via(\d+)_\d+_(\d+)_(\d+)_', v)
        if not m or min(int(m[2]), int(m[3])) / 2000 >= WIDTH[int(m[1])]: raise SystemExit(f'chip_lay_mend: marks in the via {v}: no repair known')
    return sorted(('via', v) for v in r)

def marks(text, library=(), own=(), passed=None):
    """every mark as (rule, corners, gate area). library: names of its cells; own: the marks they have by themselves, (cell, rule, place)"""
    for i in re.findall(r'<item>(.*?)</item>', text, re.S):
        if '<cell>VIA_' in i: continue                       # slivers()
        kind = re.search(r'<category>(.*?)</category>', i)[1].strip("'"); c = re.search(r'<cell>(.*?)</cell>', i); c = c and c[1]
        v = re.findall(r'<value>(.*?)</value>', i, re.S)
        xy = [tuple(map(float, q)) for q in re.findall(r'(-?[\d.]+),(-?[\d.]+)', v[0])]
        if c in library:
            if (c, kind, ' '.join(f'{a:.4f},{b:.4f}' for a, b in xy)) not in own: raise SystemExit(f'chip_lay_mend: {kind} inside the library cell {c} at {xy[0]}: not a mark it has by itself, so of this layout, and no repair known')
            passed.append((c, kind)); continue
        g = [float(q) for s in v for q in re.findall(r'\[#agate\] float: ([\d.e-]+)', s)]
        yield kind, xy, g[0] if g else None

def inside(s, k, x, y, e):
    return s[0] == k and min(s[1], s[3]) - e <= x <= max(s[1], s[3]) + e and min(s[2], s[4]) - e <= y <= max(s[2], s[4]) + e

def meets(seg, k, p):
    """does a piece along x end at this point of layer k, and one along y?"""
    return {(t[1] == t[3]) for t in seg if t[0] == k and t[1:3] != t[3:5] and any(abs(p[0] - a) < .021 and abs(p[1] - b) < .021 for a, b in ((t[1], t[2]), (t[3], t[4])))} == {True, False}

def mend(marks, gates, nets, old=()):
    """the repairs; nets is read once, so all marks are looked for together"""
    corner = {}; ant = []
    for kind, xy, g in marks:
        m = re.fullmatch(r'METAL(\d+)(\.1|_ANTENNA)', kind)
        if not m: raise SystemExit(f'chip_lay_mend: {kind} at {xy[0]}: no repair known')
        k = int(m[1])
        # both edges of a pair touch the square of half a width by half a width where the pieces overlap: the marks of one corner are together
        if m[2] == '.1': corner.setdefault((k, round(sum(p[0] for p in xy) / len(xy), 1), round(sum(p[1] for p in xy) / len(xy), 1)), []).extend(xy)
        else:       # a point inside the piece of metal: next to the middle of its first edge
            (x0, y0), (x1, y1) = xy[0], xy[1]; w = WIDTH[k] / 2; ant.append((k, x0 + (w if x1 == x0 else 0), (y0 + y1) / 2, g) if x0 == x1 else (k, (x0 + x1) / 2, y0 + w, g))
    out = set(); found = set(); master = None
    for name, ends, seg in nets:
        if ends is None: master = name; continue
        # corners of an earlier round: still wanted where the wire has not moved, metal hanging in the air where it has
        for o in old:
            if o[1] == name and meets(seg, int(o[2][5:]), (float(o[3]), float(o[4]))): out.add(o)
        for c, xy in corner.items():
            for s in seg:
                if s[0] != c[0] or s[1:3] == s[3:5]: continue
                # the corner itself: an end of a piece next to the middle of the marks, where a piece along x and one along y meet
                for p in ((s[1], s[2]), (s[3], s[4])):
                    if all(abs(p[i] - sum(q[i] for q in xy) / len(xy)) < .045 for i in (0, 1)):
                        if meets(seg, c[0], p):       # where the two pieces miss each other by a hair, a square for each
                            found.add(c)
                            for t in seg:
                                for a, b in ((t[1], t[2]), (t[3], t[4])):
                                    if t[0] == c[0] and t[1:3] != t[3:5] and abs(p[0] - a) < .021 and abs(p[1] - b) < .021: out.add(('corner', name, f'metal{c[0]}', f'{a:.4f}', f'{b:.4f}'))
        for a in ant:
            if any(inside(s, a[0], a[1], a[2], WIDTH[a[0]] / 2 + 1e-3) for s in seg):
                g = [(i, p) for i, p in ends if i != 'PIN' and abs(gates.get((master[i], p), -1) - a[3]) < 1e-6]
                if not g:       # several gates together: the smallest of them
                    q = [(gates[master[i], p], i, p) for i, p in ends if i != 'PIN' and (master[i], p) in gates]; g = [min(q)[1:]] if q else []
                if len(g) > 1:  # equal gates on one net (a clock's trunk has 16): the one nearest to the mark, not a diode at each
                    g = [min(g, key=lambda q: abs(PLACE.get(q[0], (0, 0))[0] - a[1]) + abs(PLACE.get(q[0], (0, 0))[1] - a[2]))]
                for i, p in g: out.add(('diode', name, i, p)); found.add(a)
    lost = [c for c in list(corner) + ant if c not in found]
    if lost: raise SystemExit(f'chip_lay_mend: no net found for {len(lost)} marks: {lost[:4]}')
    return sorted(out)

def sizes(limits, master, cells):
    """the next size for every output over its capacitance"""
    out = []; kind = None; full = {i.replace('\\', ''): i for i in master}         # OpenSTA writes the names without the DEF's backslashes
    for l in limits.split('\n'):
        if re.match(r'(max|min) \w+', l): kind = l.strip()
        m = re.match(r'(\S+)/(\w+)\s+[\d.]+\s+[\d.]+\s+-[\d.]+ \(VIOLATED\)', l)
        if not m:
            if 'VIOLATED' in l: raise SystemExit(f'chip_lay_mend: limits.txt: not understood: {l}')
            continue
        i = full.get(m[1].replace('\\', '')); c = re.fullmatch(r'(\w+_X)(\d+)', master.get(i, '')); n = c and c[1] + str(2 * int(c[2]))
        if kind != 'max capacitance' or n not in cells: raise SystemExit(f'chip_lay_mend: {kind} at {m[1]}/{m[2]} ({master.get(i)}): no repair known')
        out.append(('size', i, n))
    return sorted(set(out))

def delays(ends):
    """how many small buffers (about 0.03 ns each with their wires) every end needs that is early"""
    r = [(float(l.split()[0]), l.split()[1]) for l in ends.split('\n') if l.strip()]
    return [('delay', e, str(1 + math.ceil(max(0.0, -s - .015) / .02))) for s, e in r if s < 0]

def main():
    w, block = sys.argv[1:]
    lef = open(f'{w}/cells.lef').read(); names = set(re.findall(r'^MACRO (\S+)', lef, re.M)); passed = []
    own = {tuple(l.rstrip('\n').split('\t')) for l in open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../synth/chip/lay/library_marks.tsv'))}
    m = list(marks(open(f'{w}/drc_klayout.lyrdb').read(), names, own, passed))
    for c, k in sorted(set(passed)): print(f'LAY mend: {k} inside the library cell {c}: its own, not of this layout, passed over')
    g = pins(lef); g.update(pins(open(f'{w}/macros.lef').read()))
    old = [tuple(l.split()) for l in open(f'{w}/mend.txt') if l.startswith('corner')] if os.path.exists(f'{w}/mend.txt') else []
    r = mend(m, g, wires(f'{w}/{block}.def'), old)
    z = sizes(open(f'{w}/limits.txt').read(), next(wires(f'{w}/{block}.def'))[0], names); r += z
    v = slivers(open(f'{w}/drc_klayout.lyrdb').read()); r += v
    d = delays(open(f'{w}/ends_routed_hold.txt').read()); r += d
    open(f'{w}/mend.txt', 'w').writelines(' '.join(x) + '\n' for x in r)
    print(f'LAY mend: {len(m)} marks, {sum(x[0] == "corner" for x in r)} corners and {sum(x[0] == "diode" for x in r)} diodes to add, {len(z)} cells one size up, {len(d)} ends to delay, {len(v)} kinds of sliver vias to take out')

if __name__ == '__main__': main()
