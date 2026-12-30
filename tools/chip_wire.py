#!/usr/bin/env python3
"""chip_wire.py [<cells liberty>] : the delay of a long repeated wire in Nangate45, for the floorplan (K60-236).

A long wire at the top is a chain of equal buffers. For each layer, buffer and spacing this follows the chain until its
slew settles, with the library's own tables (cell delay and transition by input slew and load, the worse edge) and the
wire as R and C a micron (place.tcl's values: R from OpenROAD-flow-scripts' setRC.tcl, C measured): the buffer drives all of the wire's C and
the next input; the wire adds R x (C/2 + input) x 0.69; the slew at the far end is the root of the squares of the buffer's
slew and 0.85 x R x (C/2 + input) (30 to 70 %, the library's thresholds). Prints ns/mm for each layer: the fastest, and
the one the floorplan uses: the cheapest in buffers that stays within 15 % of it. A model: nothing is extracted, no
coupling, no via, a straight wire, typical corner."""
import os
import re
import sys

# kOhm and fF a micron. Capacitance of metal3, 5 and 6: measured on itx2d's extracted wires (K60-297, docs/chip-layout-itx.md). ASSUMED for metal7 and 8: setRC.tcl's times 1.22, what it
# lacked on the layers below in all; nothing was routed there. Until 2026-12-30 all five were setRC.tcl's: 0.104, 0.109, 0.114, 0.117, 0.095
LAYERS = {'metal3': (3.57147, 0.129), 'metal5': (1.5, 0.128), 'metal6': (1.5, 0.123), 'metal7': (0.187501, 0.1433), 'metal8': (0.187501, 0.1153)}
BUFS = ['BUF_X4', 'BUF_X8', 'BUF_X16', 'BUF_X32']


def tables(path):
    out, cell, pin, table, idx = {}, None, None, None, None
    text = open(path, errors='replace').read()
    for b in BUFS:
        s = text.index(f'  cell ({b}) {{'); e = text.index('Module', s)
        t = text[s:e]
        cap = float(re.search(r'pin \(A\).*?capacitance\s*:\s*([\d.]+)', t, re.S)[1])
        tab = {}
        for n in ('cell_fall', 'cell_rise', 'fall_transition', 'rise_transition'):
            m = re.search(n + r'\s*\(\w+\)\s*\{(.*?)\}', t, re.S)[1]
            f = lambda k: [float(x) for x in re.search(k + r'\s*\("([^"]*)"\)', m)[1].split(',')]
            tab[n] = (f('index_1'), f('index_2'), [[float(x) for x in r.split(',')] for r in re.findall(r'"([^"]*)"', m[m.index('values'):])])
        out[b] = (cap, tab)
    return out


def look(t, s, c):
    def seg(ix, x):
        i = max(0, min(len(ix) - 2, next((k for k in range(len(ix) - 1) if x <= ix[k + 1]), len(ix) - 2)))
        return i, (x - ix[i]) / (ix[i + 1] - ix[i])
    (i, a), (j, b), v = seg(t[0], s), seg(t[1], c), t[2]
    return (v[i][j] * (1 - b) + v[i][j + 1] * b) * (1 - a) + (v[i + 1][j] * (1 - b) + v[i + 1][j + 1] * b) * a


def chain(buf, r, c, L):
    """(ns a stage, slew at the far end) of L um between buffers, settled"""
    cap, t = buf
    R, C = r * L * 1e-6, c * L                      # r in ohm/um -> kohm x fF = 1e-3 ps ... in ns: ohm x fF x 1e-6
    load, tw = C + cap, r * L * (c * L / 2 + cap) * 1e-6
    s = 0.05
    for _ in range(40):
        d = max(look(t['cell_fall'], s, load), look(t['cell_rise'], s, load))
        o = max(look(t['fall_transition'], s, load), look(t['rise_transition'], s, load))
        s = (o * o + (0.85 * tw) ** 2) ** 0.5
    return d + 0.69 * tw, s


def best(path):
    bufs, out = tables(path), {}
    for l, (r, c) in LAYERS.items():
        opts = []
        for b in BUFS:
            for L in range(50, 1501, 25):
                if c * L + bufs[b][0] > {'BUF_X4': 242, 'BUF_X8': 484, 'BUF_X16': 968, 'BUF_X32': 1937}[b]:
                    continue
                d, s = chain(bufs[b], r, c, L)
                if s < 0.2:
                    opts.append((d / L * 1000, b, L, s))
        f = min(opts)
        out[l] = (f, max((o for o in opts if o[0] <= 1.15 * f[0]), key=lambda o: (o[2] / int(o[1][5:]), -o[0])))
    return out


if __name__ == '__main__':
    lib = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser('~/chiplib/orfs/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib')
    print('| layer | fastest ns/mm | buffer, every um, slew ns | used ns/mm | buffer, every um, slew ns |\n|---|---:|---|---:|---|')
    for l, (f, u) in best(lib).items():
        print(f'| {l} | {f[0]:.3f} | {f[1]}, {f[2]}, {f[3]:.3f} | {u[0]:.3f} | {u[1]}, {u[2]}, {u[3]:.3f} |')
