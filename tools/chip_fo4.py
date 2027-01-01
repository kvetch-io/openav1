#!/usr/bin/env python3
"""The delay of a library's own inverter driving four of its kind (FO4), the unit that carries a path from one process to another (docs/chip-corners.md):

    chip_fo4.py <inverter cell> <file.lib[.gz]> ...

One line a file: the delay and the output edge in ps, mean of rising and falling, from the library's tables. The inverter sits in a chain of inverters
that each drive four, so its input edge is the one that such an inverter makes. No wires. The smallest inverter of each library is meant."""
import gzip
import re
import sys


def load(path):
    return (gzip.open(path, 'rt') if path.endswith('.gz') else open(path)).read()


def group(text, i):
    """the text of the group whose { is the first one after i"""
    a = text.index('{', i); n = 0
    for m in re.compile(r'[{}]').finditer(text, a):
        n += 1 if m[0] == '{' else -1
        if n == 0:
            return text[a:m.end()]
    raise SystemExit('chip_fo4: a group without an end')


def groups(text, kind):
    return [(m[1].strip().strip('"'), group(text, m.start())) for m in re.finditer(r'(?<![\w])' + kind + r'\s*\(([^)]*)\)\s*\{', text)]


def fo4(path, cell='INV_X1', fan=4):
    """ps: (delay, edge)"""
    text = re.sub(r'/\*.*?\*/', '', load(path), flags=re.S).replace('\\\n', ' ')
    unit = {'1ns': 1000., '1ps': 1., '10ps': 10., '100ps': 100.}[re.search(r'time_unit\s*:\s*"?\s*(\w+)', text)[1]]
    nums = lambda s: [float(v) for v in re.findall(r'[-+]?[0-9.]+(?:[eE][-+]?[0-9]+)?', s)]
    tmpl = {n: g for n, g in groups(text[:text.index('cell ') if 'cell ' in text else None], 'lu_table_template')}
    m = re.search(r'(?<!\w)cell\s*\(\s*"?' + re.escape(cell) + r'"?\s*\)', text)
    if not m:
        raise SystemExit(f'chip_fo4: no cell {cell} in {path}')
    pins = groups(group(text, m.start()), 'pin'); inp = next(g for _, g in pins if re.search(r'direction\s*:\s*"?input', g)); outp = next(g for _, g in pins if re.search(r'direction\s*:\s*"?output', g))
    cap = float(re.search(r'(?<!\w)capacitance\s*:\s*"?([0-9.eE+-]+)', inp)[1]) * fan; tab = {}
    for name in ('cell_rise', 'cell_fall', 'rise_transition', 'fall_transition'):
        t, g = groups(outp, name)[0]; ax = []
        for k in (1, 2):
            src = g if re.search(rf'index_{k}', g) else tmpl[t]; ax.append((re.search(rf'variable_{k}\s*:\s*"?(\w+)', tmpl[t])[1], nums(re.search(rf'index_{k}\s*\(([^)]*)\)', src)[1])))
        v = nums(re.search(r'values\s*\(([^)]*)\)', g)[1]); n = len(ax[1][1]); v = [v[i * n:(i + 1) * n] for i in range(len(ax[0][1]))]
        if 'net_transition' not in ax[0][0]:
            ax.reverse(); v = [list(r) for r in zip(*v)]
        tab[name] = (ax[0][1], ax[1][1], v)
    def at(name, slew):
        x, y, v = tab[name]
        i = max(0, min(len(x) - 2, sum(q <= slew for q in x) - 1)); j = max(0, min(len(y) - 2, sum(q <= cap for q in y) - 1))
        a, b = (slew - x[i]) / (x[i + 1] - x[i]), (cap - y[j]) / (y[j + 1] - y[j])
        return (v[i][j] * (1 - b) + v[i][j + 1] * b) * (1 - a) + (v[i + 1][j] * (1 - b) + v[i + 1][j + 1] * b) * a
    r = f = tab['cell_rise'][0][1]
    for _ in range(50):
        r, f = at('rise_transition', f), at('fall_transition', r)
    return (at('cell_rise', f) + at('cell_fall', r)) / 2 * unit, (r + f) / 2 * unit


if __name__ == '__main__':
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    for p in sys.argv[2:]:
        d, e = fo4(p, sys.argv[1]); print(f'{p.split("/")[-1]}\t{sys.argv[1]}\tdelay {d:.2f} ps\tedge {e:.2f} ps')
