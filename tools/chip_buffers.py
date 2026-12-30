#!/usr/bin/env python3
"""chip_buffers.py <synthesis directory> <units.tsv>: how many buffers synthesis put into a flat netlist, cells and area by unit (K60-297)

They are put in before any cell has a place; a layout takes them out and builds its own along the wires (synth/chip/lay/lay.tcl, drop_buffers). Two kinds in netlist_rd.v: those of the mapping
(ABC, named like every cell) and those of OpenROAD's repair_design (gain<n>). A cell belongs to the unit with the longest path that holds it (synth/chip/floor/units.tsv)."""
import collections
import os
import re
import sys

HEAD = re.compile(r'^\s*(\w+)\s+(\\\S+|\w+)\s*\((.*)')
clean = lambda s: re.sub(r'[\\\s]', '', s)


def areas():
    a, k = {}, None
    for l in open(os.environ.get('LIB') or os.path.expanduser('~/chiplib/orfs/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib')):
        m = re.match(r'\s*cell\s*\(\s*"?(\w+)"?\s*\)', l)
        if m: k = m[1]
        m = re.match(r'\s*area\s*:\s*([\d.]+)', l)
        if m and k and k not in a: a[k] = float(m[1])
    return a


def whole(f, area):
    """[cells, um2] of the mapping's buffers, the repair's buffers and everything else in one netlist (every module is there once: bin/chip_synth.sh makes them unique)"""
    t = {'mapping': [0, 0.0], 'repair': [0, 0.0], 'other': [0, 0.0]}
    for l in open(f):
        m = HEAD.match(l)
        if not m or m[1] not in area: continue
        k = 'other' if not m[1].startswith(('BUF_X', 'CLKBUF_X')) else 'repair' if re.search(r'(^|/)gain\d+$', clean(m[2])) else 'mapping'
        t[k][0] += 1; t[k][1] += area[m[1]]
    return t


def main():
    d, uf = sys.argv[1:3]; area = areas(); units = {}; what = {}
    for l in open(uf):
        c = l.rstrip('\n').split('\t')
        if l.startswith('#') or len(c) < 2: continue
        what[c[0]] = c[2] if len(c) > 2 else ''
        for p in re.split(r'[ ,]+', c[1].strip()): units['' if p == '.' else p] = c[0]
    memo = {}
    def unit(name):
        p = name.rsplit('/', 1)[0].replace('/', '.') if '/' in name else ''
        if p not in memo:
            q = p
            while q not in units and q: q = q.rsplit('.', 1)[0] if '.' in q else ''
            memo[p] = units.get(q, '?')
        return memo[p]
    tot = collections.defaultdict(lambda: [0, 0.0, 0, 0, 0.0]); n = 0
    for l in open(os.path.join(d, 'netlist_rd.v')):
        m = HEAD.match(l)
        if not m or m[1] not in area: continue
        name = clean(m[2]); t = tot[unit(name)]; a = area[m[1]]; n += 1; t[0] += 1; t[1] += a
        if m[1].startswith(('BUF_X', 'CLKBUF_X')): t[3 if re.search(r'(^|/)gain\d+$', name) else 2] += 1; t[4] += a
    allt = [sum(t[i] for t in tot.values()) for i in range(5)]; assert allt[0] == n, (allt[0], n)
    print(f'{d}: {n} library cells, {allt[2]} buffers of the mapping, {allt[3]} of the repair')
    a, b = whole(os.path.join(d, 'netlist.v'), area), whole(os.path.join(d, 'netlist_rd.v'), area)
    print('\n| | netlist.v: the published size (tools/chip_figures.py) | netlist_rd.v: repaired for load, the clock figures | the repair adds |\n|---|---:|---:|---:|')
    for k, n in (('mapping', 'buffers of the mapping'), ('repair', 'buffers of the repair'), ('other', 'all other cells')):
        print(f'| {n} | {a[k][0]:,} cells, {a[k][1]:,.0f} um2 | {b[k][0]:,} cells, {b[k][1]:,.0f} um2 | {b[k][0] - a[k][0]:+,} cells, {b[k][1] - a[k][1]:+,.0f} um2 |')
    x, y = [[sum(v[i] for v in t.values()) for i in (0, 1)] for t in (a, b)]
    print(f'| **sum, memories not counted** | {x[0]:,} cells, {x[1]:,.0f} um2 | {y[0]:,} cells, {y[1]:,.0f} um2 | {y[0] - x[0]:+,} cells, {y[1] - x[1]:+,.0f} um2 |\n\nBy unit, netlist_rd.v:\n')
    print('| unit | what | cells | um2 | buffers, mapping | buffers, repair | of the cells | buffers um2 | of the area |\n|---|---|---:|---:|---:|---:|---:|---:|---:|')
    for b, t in sorted(tot.items(), key=lambda q: -q[1][4]) + [('**all**', allt)]:
        print(f"| {b} | {what.get(b, '')} | {t[0]:,} | {t[1]:,.0f} | {t[2]:,} | {t[3]:,} | {100 * (t[2] + t[3]) / t[0]:.1f} % | {t[4]:,.0f} | {100 * t[4] / t[1]:.1f} % |")


main()
