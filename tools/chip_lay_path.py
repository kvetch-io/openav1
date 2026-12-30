#!/usr/bin/env python3
"""Where the time of a path goes: tools/chip_lay_path.py <file of report_checks with fields slew cap input fanout net> ...   (K60-297)

The first path of each file: from the clock edge at the first register to the last data pin, split into the register's own delay, gates, buffers and inverters, and wires (the
delay from an output pin to the input pin it drives). The three parts and the register add up to the whole; setup time and clock skew are printed beside it."""
import re, sys

def split(text):
    n = 0; r = dict(register=0., gates=0., buffers=0., wires=0.); k = dict(gates=0, buffers=0); ends = re.findall(r'^(?:Startpoint|Endpoint): (\S+)', text, re.M)[:2]; begun = False; t0 = t = None; setup = slack = None; prev = None
    for l in text.split('\n'):
        m = re.match(r'\s*(?:\d+\s+)?((?:-?[\d.]+\s+)+)[\^v] (\S+) \((\S+)\)$', l)
        if m:
            f = [float(x) for x in m[1].split()]; pin = m[2].rsplit('/', 1)[-1] if '/' in m[2] else m[2]; cell = m[3]
            if not begun: t0 = f[-1]; begun = True; last = cell; first = cell == 'in'; continue
            if m[2].rsplit('/', 1)[0] == prev:       # the second line of a cell: its output
                kind = 'buffers' if re.match(r'(CLK)?(BUF|INV)_', cell) else 'gates'; r[kind] += f[-2]; k[kind] += 1; prev = None
            elif prev is None and not first and r['register'] == 0. and t is None: r['register'] = f[-2]
            else: r['wires'] += f[-2]; prev = m[2].rsplit('/', 1)[0]
            t = f[-1]
        elif 'data arrival time' in l and begun: break
    for w, x in (('setup', r'(-?[\d.]+)\s+-?[\d.]+\s+library setup time'), ('slack', r'(-?[\d.]+)\s+slack')):
        q = re.search(x, text); r[w] = float(q[1]) if q else None
    return ends, t - t0, r, k

if __name__ == '__main__':
    for p in sys.argv[1:]:
        ends, whole, r, k = split(open(p).read()); s = r['register'] + r['gates'] + r['buffers'] + r['wires']
        print(f"{p}: {ends[0]} to {ends[1]}, {whole:.3f} ns: register {r['register']:.3f}, {k['gates']} gates {r['gates']:.3f}, {k['buffers']} buffers and inverters {r['buffers']:.3f}, wires {r['wires']:.3f} ({100 * r['wires'] / whole:.0f} %); setup {r['setup']}, slack {r['slack']}")
        if abs(s - whole) > .003 * (len(k) + k['gates'] + k['buffers']) ** .5 + .003: raise SystemExit(f'the parts add up to {s:.3f}, not {whole:.3f}')
