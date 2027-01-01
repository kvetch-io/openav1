#!/usr/bin/env python3
"""Libraries of one corner for a timing run of a netlist made at the typical one (docs/chip-corners.md):

    chip_corner_libs.py <out dir> <typical .lib> <macros.lib> <name>=<corner .lib> ...

Writes <name>.lib for every corner: the cells as released, without the default wire load (OpenSTA applies it silently, see bin/chip_synth.sh), and
with TAPCELL_X1 of the typical file, which the release does not have (a cell without pins or timing). The memories' models have no corners. So
macros.lib is written once a corner as macros_<name>.lib, its access, setup and hold times and output edges times one factor: how much slower or faster the
same corner makes logic, taken as the delay of an inverter that drives four of its kind behind a chain of such inverters (INV_X1, mean of the rising and the falling edge). ASSUMED: a memory
follows supply, temperature and process as logic does. Prints the factors, and the ratio corner / typical in the middle of the tables for groups of cells: the middle of a table has the
same load in every corner of this library and an input edge that is as much slower as the corner is."""
import os
import re
import statistics
import sys

from chip_fo4 import fo4


def tables(path):
    """{(cell, pin, n-th timing group of it, table name): values} and the set of cells with a flip-flop or latch"""
    out, seq, stack, n = {}, set(), [], {}
    text = re.sub(r'/\*.*?\*/', '', open(path).read(), flags=re.S).replace('\\\n', ' ')
    for m in re.finditer(r'(\w+)\s*\(([^(){};]*)\)\s*\{|\}|values\s*\(([^)]*)\)', text):
        if m[0] == '}':
            stack.pop()
        elif m[1]:
            stack.append((m[1], m[2].strip().strip('"')))
            cell = next((v for k, v in stack if k == 'cell'), None)
            if m[1] in ('ff', 'latch', 'statetable'):
                seq.add(cell)
            if m[1] == 'timing':
                pin = next((v for k, v in stack if k == 'pin'), ''); n[cell, pin] = n.get((cell, pin), -1) + 1
        elif any(k == 'timing' for k, _ in stack):
            cell = next(v for k, v in stack if k == 'cell'); pin = next((v for k, v in stack if k == 'pin'), '')
            out[cell, pin, n[cell, pin], stack[-1][0]] = [float(x) for x in re.findall(r'[-+0-9.eE]+', m[3])]
    return out, seq


def ratios(a, b, want):
    r = [b[k][len(v) // 2] / v[len(v) // 2] for k, v in a.items() if want(k) and v[len(v) // 2] > 0]
    r.sort()
    return r


def main():
    out, typ, macros = sys.argv[1:4]
    os.makedirs(out, exist_ok=True)
    t, seq = tables(typ)
    tap = re.search(r'\n\s*cell \(TAPCELL_X1\) \{.*?\n  \}\n', open(typ).read(), re.S)[0]
    for a in sys.argv[4:]:
        name, path = a.split('=')
        c, _ = tables(path)
        if set(c) - set(t) or set(t) - set(c):
            raise SystemExit(f'{path}: not the same delay tables as {typ}')
        text = re.sub(r'(?m)^[ \t]*default_wire_load[ \t]*:.*\n', '', open(path).read())
        if 'TAPCELL_X1' not in text:
            i = text.rindex('}'); text = text[:i] + tap + text[i:]
        open(f'{out}/{name}.lib', 'w').write(text)
        d0, d1 = fo4(typ), fo4(path); k = d1[0] / d0[0]
        print(f'{name}\tinverter driving four\t{d1[0]:.2f} ps, edge {d1[1]:.2f} ps\ttimes {k:.3f} and {d1[1] / d0[1]:.3f}')
        for what, want in (('delay, cells without a clock', lambda k: k[0] not in seq and k[3].startswith('cell_')),
                           ('  of them the inverters and buffers', lambda k: re.match('(INV|BUF|CLKBUF)_', k[0]) and k[3].startswith('cell_')),
                           ('  NAND and NOR', lambda k: re.match('(NAND|NOR)', k[0]) and k[3].startswith('cell_')),
                           ('clock to output, flip-flops DFF_X*', lambda k: re.match('DFF_X', k[0]) and k[3].startswith('cell_')),
                           ('output edge, cells without a clock', lambda k: k[0] not in seq and k[3].endswith('_transition'))):
            r = ratios(t, c, want)
            print(f'{name}\t{what}\t{len(r)} tables\tmedian {statistics.median(r):.3f}\t5 % {r[len(r) // 20]:.3f}\t95 % {r[-1 - len(r) // 20]:.3f}')
        def scale(m):
            return m[1] + re.sub(r'[0-9.]+', lambda x: f'{float(x[0]) * k:.5f}', m[2]) + m[3]
        m, n = re.subn(r'(values \()([^)]*)(\))', scale, open(macros).read())
        open(f'{out}/macros_{name}.lib', 'w').write(m)
        print(f'{name}\tmemories\t{n} figures times {k:.3f}')


main()
