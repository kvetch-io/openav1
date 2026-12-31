#!/usr/bin/env python3
"""dividers.py <waivers> <directory yosys ran in> <name>=<cells.il> ...: every division and modulo in what slang read, before yosys optimises anything.

Each cells.il is `dump t:$div t:$mod t:$divfloor t:$modfloor` of one configuration (tools/check_dividers.sh). A divisor that is
  not a constant        is an error: Vivado builds the divider, in one clock (BUG-111: 140 levels). Yosys may make small logic of it and says nothing
  no power of two       needs a line in the waivers: <file> | <the expression as written> | <why it is small>
  a power of two        is wiring
A waiver that fits nothing is an error too. "Not a constant" means after elaboration: a parameter, a genvar or an unrolled loop's index is one, a
function's argument is not, even where the call gives a constant. Prints an OK line."""
import collections
import os
import re
import sys

wfile, root, *ins = sys.argv[1:]


def text(src):
    """the RTL a cell comes from: <path>:<line>.<col>-<line>.<col> -> (file, line, the text between)"""
    m = re.match(r'(.*):(\d+)\.(\d+)-(\d+)\.(\d+)$', src.split('|')[-1])
    if not m:
        return src, 0, '?'
    path, a, ca, b, cb = m[1], *map(int, m.groups()[1:])
    path = path if os.path.isabs(path) else os.path.join(root, path)
    lines = open(path).read().split('\n')[a - 1:b]
    lines[-1] = lines[-1][:cb - 1]
    lines[0] = lines[0][ca - 1:]
    return os.path.basename(path), a, ' '.join(' '.join(lines).split())


def value(sig):
    """a constant as RTLIL writes it (16, 5'00011), or None: a wire, a slice, an undefined bit"""
    if re.fullmatch(r'-?\d+', sig):
        return int(sig)
    m = re.fullmatch(r"\d+'(?:s)?([01]+)", sig)
    return int(m[1], 2) if m else None


found = collections.defaultdict(lambda: collections.defaultdict(set))   # (file, line, text, kind) -> configuration -> cells
cells = 0
for arg in ins:
    name, path = arg.split('=', 1)
    src = cell = mod = None
    n = 0
    for line in open(path):
        s = line.strip()
        if s.startswith('module '):
            mod = s.split()[1]
        elif s.startswith('attribute \\src '):
            src = s.split('"')[1]
        elif s.startswith('cell '):
            _, typ, cell = s.split(None, 2)
        elif s.startswith('connect \\B '):
            v = value(s[len('connect \\B '):].split('  #')[0].strip())
            kind = 'signal' if v is None else 'wire' if v > 0 and v & (v - 1) == 0 else 'const'
            found[(*text(src), kind)][name].add((mod, cell))
            n += 1
    cells += n
    print(f'{name}: {n} divisions and modulos')

waive = {}
for ln in open(wfile):
    if ln.strip() and not ln.startswith('#'):
        f, t, why = (x.strip() for x in ln.split(' | ', 2))
        waive[(f, ' '.join(t.split()))] = why
bad, used = 0, set()
for (f, line, t, kind), by in sorted(found.items()):
    where = f"{f}:{line} `{t}` ({', '.join(f'{k} {len(c)}' for k, c in by.items())})"
    if kind == 'signal':
        print(f'%Error: the divisor is a signal: {where}'); bad += 1
    elif kind == 'const' and (f, t) in waive:
        print(f'waived: {where}: {waive[(f, t)]}'); used.add((f, t))
    elif kind == 'const':
        print(f'%Error: a constant that is no power of two, not in {os.path.basename(wfile)}: {where}'); bad += 1
    else:
        print(f'power of two: {where}')
for k in sorted(set(waive) - used):
    print(f'%Error: a waiver that fits nothing: {k[0]} | {k[1]}'); bad += 1
if bad:
    print(f'dividers: {bad} errors'); sys.exit(1)
print(f"OK: {{'configs': {len(ins)}, 'dividers': 0, 'waived': {len(used)}, 'by_power_of_two': {sum(k[3] == 'wire' for k in found)}}}")
