#!/usr/bin/env python3
"""chip_hold_out.py units <decoder run> <units.tsv>          the laid-out blocks' instances in the decoder's netlist, as units for tools/chip_cut_wires.py
chip_hold_out.py lib <in.lib> <out.lib>                     the memories' library with a hold time (HOLD ns, the one the layouts assume) beside every setup time
chip_hold_out.py table <report> <out.tsv>                   the outputs' readers, and per block how many have less than nothing, and less than the rule, in front of them

A laid-out block holds its outputs for a reader without a hold time and with nothing in front (docs/chip-layout-itx.md). This finds the readers where that is
too kind: "front" is the delay of the gates between the block's pin and the register or memory behind it, less what that wants its input held for."""
import collections
import os
import re
import sys

BLOCKS = ('itx2d', 'ipred', 'sr_stream', 'blk_syntax', 'cdef_dir', 'msac', 'mc_filt')
HOLD = 0.05
RULE = 0.13             # skew 0.10 and margin 0.03, on top of the reader's own hold time


def units(run, out):
    s = open(os.path.join(run, 'netlist.v')).read(); mods = {}
    for m in re.finditer(r'(?ms)^module (\\\S+|\w+)\s*\(.*?^endmodule', s):
        mods[m[1].strip('\\')] = [(a.strip('\\'), b.strip('\\')) for a, b in re.findall(r'(?m)^  (\\\S+|[A-Za-z_]\w*)\s+(\\\S+|\w+)\s*\(\s*$', m[0])]
    base = lambda n: re.split(r'[\\$]', re.sub(r'^\$paramod(\$[0-9a-f]+)?\\+', '', n))[0]
    found = []

    def walk(m, path):
        for a, b in mods.get(m, []):
            if a in mods:
                if any(re.search(r'g_e\[[1-9]\]', x) for x in path + [b]): continue       # tile engines 1 and up are copies of engine 0
                if base(a) in BLOCKS: found.append((base(a), '.'.join(path + [b])))
                else: walk(a, path + [b])
    walk('dec_host', []); n = collections.Counter()
    with open(out, 'w') as o:
        o.write('# unit\tinstance\twhat\nrest\t.\teverything else\n')
        for b, p in found: o.write(f'{b}_{n[b]}\t{p}\t{b}\n'); n[b] += 1
    print('blocks found:', dict(n)); missing = set(BLOCKS) - set(n)
    if missing: sys.exit(f'chip_hold_out: no instance of {sorted(missing)}')


def lib(src, dst):
    def add(m):
        return m[0] + ' ' + re.sub(r'values\s*\(\s*"[^"]*"\s*\)', f'values ("{HOLD}")', m[0].replace('setup_rising', 'hold_rising'))
    t, n = re.subn(r'timing\s*\(\)\s*\{[^{}]*setup_rising[^{}]*(?:\{[^{}]*\}[^{}]*)*\}', add, open(src).read())
    if not n or 'hold_rising' in open(src).read(): sys.exit(f'chip_hold_out: {src}: {n} setup times, or it has hold times already')
    open(dst, 'w').write(t); print('hold times added:', n)


def table(rep, out):
    text = open(rep).read(); rows = []; none = collections.Counter(); missing = 0
    if not re.search(r'(?m)^END$', text): sys.exit(f'chip_hold_out: {rep} is not complete')
    for b in re.split(r'(?m)^PIN ', text)[1:]:
        d, u, s, p = b.split('\n')[0].split(' '); sl = re.search(r'(-?[\d.]+)\s+slack', b)
        if '\nMISSING' in b: missing += 1; continue
        if not sl: none[d] += 1; continue
        cell, pin = p.rsplit('/', 1); prev = arr = None
        for l in b.splitlines():                # the report names drivers' outputs: the pin's arrival is that of the driver before its cell, without wires
            m = re.match(r'\s+[\d.-]+\s+([\d.-]+) [\^v] (\S+)/(\S+) \(', l)
            if m:
                if m[2] == cell: arr = float(m[1]) if m[3] == pin else prev; break
                prev = float(m[1])
        end = re.search(r'Endpoint: (\S+)', b)[1]
        if arr is None: missing += 1; continue
        mem = bool(re.search(re.escape(end) + r'/\S+ \(c(?:sram|rom)_', b))
        rows.append((float(sl[1]) - arr, d, u, s, p, end, 'memory' if mem else 'register'))
    rows.sort()
    with open(out, 'w') as o:
        o.write('front_ns\tblock\treader_unit\tsignal\tpin\tend\tkind\n')
        for r in rows: o.write(f'{r[0]:.4f}\t' + '\t'.join(r[1:]) + '\n')
    print(f'{len(rows)} readers\' pins; without a hold path {sum(none.values())}, not found {missing}')
    print('block\tsignals\tworst front ns\tsignals below 0\tof them into a memory\tsignals below the rule')
    worst = {}
    for r in rows: worst.setdefault((r[1], r[3]), r)
    for d in sorted({k[0] for k in worst}):
        v = [r for k, r in worst.items() if k[0] == d]
        print(f'{d}\t{len(v)}\t{min(r[0] for r in v):.3f}\t{sum(r[0] < 0 for r in v)}\t{sum(r[0] < 0 and r[6] == "memory" for r in v)}\t{sum(r[0] < RULE for r in v)}')


if __name__ == '__main__':
    {'units': units, 'lib': lib, 'table': table}[sys.argv[1]](*sys.argv[2:])
