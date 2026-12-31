#!/usr/bin/env python3
"""chip_cut_wires.py <decoder run> <units.tsv> <out directory> [--pins]

Which part of the decoder every cell, macro and wire belongs to, from the hierarchical chip netlist itself
(<run>/netlist.v of bin/chip_synth.sh): the base of the cut list and floorplan (docs/chip-floorplan.md, K60-236).
<units.tsv> names the units by instance path; a cell or macro belongs to the unit with the longest path that holds it.

Every net is followed through the hierarchy bit by bit, so a wire that passes through a module's ports (from a tile
engine through tile_engines and dec_top into recon_top) counts once, between the units its real driver and loads are in.
Writes <out>/
    units.tsv      unit, cells, flip-flops, cell area um2, SRAM macros and bits, ROM macros and bits
    macros.tsv     unit, macro cell, module, array, width, depth, bits, ports, 1 if reads and writes share one port
    wires.tsv      driving unit, receiving unit, signals (bits), how many of them a flip-flop or a macro drives
    nets.tsv       a line a crossing signal: name, driver unit and pin, 1 if a flip-flop or macro, the receiving units
    bundles.tsv    the same signals counted: how many, driver unit, 1 if a flip-flop or macro drives, the receiving units
                   (tools/chip_floor.py's input: a signal to three units is one line here, three in wires.tsv)
    pins.tsv       with --pins: a line a crossing signal and receiving unit: driver unit, unit, signal, the loads' pins as
                   the flat repaired netlist names them (synth/chip/floor/cross.tcl reads it)
    ports.tsv      a line a port bit of every unit that is one instance: unit, module, port bit, the signal outside (nets.tsv's name)
The chip's own pins are the unit "die". Constants are not wires; clk and rst are left out (they go to every unit), and what a clock gate drives. A loaded net without a driver is
counted in the last line; a net with two drivers ends the run."""
import argparse
import collections
import os
import re
import sys

TOK = re.compile(r"\\(\S+) ?(?:\[(\d+)(?::(\d+))?\])?|(\d+)'b([01xz]+)|([A-Za-z_][\w$]*)(?: ?\[(\d+)(?::(\d+))?\])?")
DECL = re.compile(r'^  (input|output|inout|wire|reg|supply0|supply1)(?: signed)? (?:\[(-?\d+):(-?\d+)\] )?(\\\S+|[\w$]+)\s*;')
HEAD = re.compile(r'^  (\\\S+|[A-Za-z_][\w$]*)\s+(\\\S+|[\w$]+)\s*\(\s*$')
PIN = re.compile(r'^    \.(\\\S+ |[\w$]+)\s*\((.*)\),?\s*$')
CLOCKS = ('clk', 'rst')


class Mod:
    __slots__ = ('ports', 'subs', 'leaves', 'macros', 'cells', 'ff', 'area', 'const')


def cells_of(libf):
    """cell -> (area, {output pins}, is a flip-flop) of a liberty file"""
    out, cur, pin = {}, None, None
    for l in open(libf, errors='replace'):
        m = re.match(r'\s*cell\s*\(\s*"?(\w+)"?\s*\)', l)
        if m:
            cur = out[m[1]] = [0.0, set(), False]; pin = None
            continue
        if cur is None:
            continue
        m = re.match(r'\s*area\s*:\s*([\d.]+)', l)
        if m and pin is None:
            cur[0] = float(m[1])
        if re.match(r'\s*(ff|latch)\s*\(', l):
            cur[2] = True
        m = re.match(r'\s*(?:pin|bus)\s*\(\s*"?(\w+)"?\s*\)', l)
        if m:
            pin = m[1]
        if pin and re.search(r'\bdirection\s*:\s*"?output', l):
            cur[1].add(pin)
    return out


def bits(expr, wid):
    """an expression's bits, most significant first: 'name[3]', 'name', or None for a constant"""
    out = []
    for t in TOK.finditer(expr):
        if t[4]:
            out += [None] * int(t[4])
            continue
        n = t[1] if t[1] is not None else t[6]
        a, b = (t[2], t[3]) if t[1] is not None else (t[7], t[8])
        if a is None:
            w = wid.get(n)
            if w is None:
                out.append(n)
                continue
            a, b = w
        elif b is None:
            out.append(f'{n}[{a}]')
            continue
        a, b = int(a), int(b)
        out += [f'{n}[{i}]' for i in (range(a, b - 1, -1) if a >= b else range(a, b + 1))]
    return out


def finish(name, wid, ndir, insts, asg, lib, macs):
    uf = {}

    def root(x):
        while uf.get(x, x) != x:
            uf[x] = uf.get(uf[x], uf[x]); x = uf[x]
        return x
    const = set()
    for a in asg:
        l, r = a.strip()[7:].rstrip(';').split(' = ', 1)
        l, r = bits(l, wid), bits(r, wid)
        if len(l) != len(r):
            sys.exit(f'{name}: assign of {len(r)} bits to {len(l)}: {a[:200]}')
        for x, y in zip(l, r):
            if y is None:
                const.add(x)
            elif root(x) != root(y):
                uf[root(x)] = root(y)
    m = Mod()
    m.ports = {p: (d, [root(x) for x in bits('\\' + p + ' ', wid)]) for p, d in ndir.items()}
    m.subs, m.macros, m.leaves, m.cells, m.ff, m.area = [], [], [], 0, 0, 0.0
    keep = {x for _, b in m.ports.values() for x in b}
    leaf = []
    for t, n, pins in insts:
        if t in lib:
            leaf.append((t, n, pins)); m.cells += 1; m.ff += lib[t][2]; m.area += lib[t][0]
        else:
            c = {p: [None if x is None else root(x) for x in bits(e, wid)] for p, e in pins}
            (m.macros if t in macs else m.subs).append((n, t, c))
            keep |= {x for b in c.values() for x in b if x is not None}
    for t, n, pins in leaf:
        for p, e in pins:
            for x in bits(e, wid):
                if x is not None and root(x) in keep:
                    m.leaves.append((root(x), n, p, p in lib[t][1], lib[t][2]))
    m.const = {root(x) for x in const}
    return m


def parse(path, lib, macs):
    """module name -> Mod; the nets kept are those on ports, on sub-module pins and on macros"""
    mods, name = {}, None
    for line in open(path):
        if name is None:
            h = re.match(r'module (\\\S+|[\w$]+)', line)
            if h:
                name, wid, ndir, insts, asg, buf, inst = h[1].lstrip('\\'), {}, {}, [], [], None, None
            continue
        if line.startswith('endmodule'):
            mods[name] = finish(name, wid, ndir, insts, asg, lib, macs); name = None
            continue
        if inst is not None:
            if buf is None and line.strip() == ');':
                insts.append(inst); inst = None
                continue
            buf = line.rstrip('\n') if buf is None else buf + ' ' + line.strip()
            if buf.rstrip().endswith((')', '),')) and buf.count('(') == buf.count(')'):
                p = PIN.match(buf)
                if not p:
                    sys.exit(f'{name}: pin not understood: {buf[:200]!r}')
                inst[2].append((p[1].strip().lstrip('\\'), p[2])); buf = None
            continue
        if buf is not None:                       # an assign over several lines
            buf += ' ' + line.strip()
            if line.rstrip().endswith(';'):
                asg.append(buf); buf = None
            continue
        d = DECL.match(line)
        if d:
            n = d[4].lstrip('\\')
            wid[n] = (int(d[2]), int(d[3])) if d[2] else None
            if d[1] in ('input', 'output', 'inout'):
                ndir[n] = d[1]
            continue
        h = HEAD.match(line)
        if h:
            inst = (h[1].lstrip('\\'), h[2].lstrip('\\'), [])
        elif line.startswith('  assign '):
            if line.rstrip().endswith(';'):
                asg.append(line)
            else:
                buf = line.rstrip('\n')
        elif line.strip() and not line.startswith((');', ', ')):   # the port list may take several lines
            sys.exit(f'{name}: line not understood: {line[:200]!r}')
    return mods


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('run'); ap.add_argument('units'); ap.add_argument('out'); ap.add_argument('--pins', action='store_true')
    ap.add_argument('--top', default='dec_host')
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    libd = os.path.join(a.run, 'lib')
    lib = cells_of([os.path.join(libd, f) for f in sorted(os.listdir(libd)) if f.endswith('.lib')][0])
    macs = {}
    for l in list(open(os.path.join(a.run, 'mems.tsv')))[1:]:
        t = l.rstrip('\n').split('\t')
        if t[0] in ('SRAM', 'ROM'):
            macs[t[1]] = t
    units = [l.rstrip('\n').split('\t') for l in open(a.units) if l.strip() and l[0] != '#']
    where = {('' if u[1] == '.' else u[1]): u[0] for u in units}
    mods = parse(os.path.join(a.run, 'netlist.v'), lib, macs)
    print(f'{len(mods)} modules read', flush=True)

    def unit(path):
        while path not in where:
            path = path.rpartition('.')[0]
        return where[path]
    drv, lds, name, alias = {}, collections.defaultdict(list), [], {}
    size, mrows, portrows = collections.defaultdict(lambda: [0, 0, 0.0, 0, 0, 0, 0]), [], []

    def new(n):
        name.append(n)
        return len(name) - 1

    def drive(g, u, pin, reg):
        if g in drv:
            sys.exit(f'two drivers on {name[g]}: {drv[g]} and {pin}')
        drv[g] = (u, pin, reg)

    def walk(mn, path, sl, net):
        """sl: the path as the flat netlist writes it (/ between instances; a generate block's dot is in the instance's own
        name); net: the module's net -> the flat net's number (None: a constant, or a clock)"""
        m, u, pre = mods[mn], unit(path), path + '.' if path else ''
        s = size[u]; s[0] += m.cells; s[1] += m.ff; s[2] += m.area
        for x in m.const:
            net.setdefault(x, None)

        def gid(x):
            if x is None:
                return None
            if x not in net:
                net[x] = new(pre + x)
            return net[x]
        for x, n, p, o, ff in m.leaves:
            g = gid(x)
            if g is None:
                continue
            if o:
                drive(g, u, f'{sl}{n}/{p}', ff)
            else:
                lds[g].append((u, f'{sl}{n}/{p}'))
        for n, t, c in m.macros:
            r = macs[t]; k = 3 if r[0] == 'SRAM' else 5
            s[k] += 1; s[k + 1] += int(r[6])
            mrows.append((u, t, r[2].split('$')[0], r[3], r[4], r[5], r[6], r[11].strip(), r[12] if len(r) > 12 else '0'))
            for p, bs in c.items():
                for i, x in enumerate(bs):
                    g = gid(x)
                    if g is None:
                        continue
                    pn = f'{sl}{n}/{p}' + ('' if len(bs) == 1 else f'[{len(bs) - 1 - i}]')
                    if re.fullmatch(r'R\d+_Q', p):
                        drive(g, u, pn, True)
                    else:
                        lds[g].append((u, pn))
        for n, t, c in m.subs:
            sub, inside = mods[t], {}
            for p, bs in c.items():
                d, inner = sub.ports[p]
                if not bs:
                    continue                          # left open
                if len(bs) != len(inner):
                    sys.exit(f'{path}.{n}.{p}: {len(bs)} bits on a port of {len(inner)}')
                for x, y in zip(bs, inner):
                    g = gid(x)
                    if y not in inside or (inside[y] is None and d == 'output'):
                        inside[y] = g
                    elif g is not None and inside[y] is not None and g != inside[y]:
                        alias[g] = inside[y]           # one inner net on two ports: the outer nets are one
            if pre + n in where:
                for p, (d, b) in sub.ports.items():
                    portrows.extend([(where[pre + n], t, p if len(b) == 1 else f'{p}[{len(b) - 1 - i}]', inside[y]) for i, y in enumerate(b) if inside.get(y) is not None])
            walk(t, pre + n, f'{sl}{n}/', inside)

    outer = {}
    for p, (d, b) in mods[a.top].ports.items():      # the chip's own pins are a unit too: "die"
        for x in b:
            outer.setdefault(x, None if p in CLOCKS else new(x))
            if d == 'input' and outer[x] is not None:
                drive(outer[x], 'die', x, False)
            elif d == 'output' and outer[x] is not None:
                lds[outer[x]].append(('die', x))
    walk(a.top, '', '', outer)

    def al(g):
        while g in alias:
            g = alias[g]
        return g
    for g in list(alias):
        h = al(g)
        if g == h:
            continue
        lds[h] += lds.pop(g, [])
        if g in drv:
            if h in drv:
                sys.exit(f'two drivers on joined nets {name[g]} and {name[h]}')
            drv[h] = drv.pop(g)
    with open(os.path.join(a.out, 'ports.tsv'), 'w') as o:
        for u, t, p, g in portrows:
            o.write(f'{u}\t{t}\t{p}\t{name[al(g)]}\n')
    wires, nodrv, crossing = collections.defaultdict(lambda: [0, 0]), [], 0
    bundle = collections.Counter()
    fn = open(os.path.join(a.out, 'nets.tsv'), 'w')
    fp = open(os.path.join(a.out, 'pins.tsv'), 'w') if a.pins else None
    for g, ls in lds.items():
        if g not in drv:
            if ls:
                nodrv.append(name[g])
            continue
        d, us = drv[g], collections.defaultdict(list)
        for u, p in ls:
            us[u].append(p)
        to = sorted(u for u in us if u != d[0])
        if not to:
            continue
        if d[1].endswith('/GCK'):                             # behind a clock gate: a clock, with a tree of its own
            continue
        crossing += 1
        fn.write(f'{name[g]}\t{d[0]}\t{d[1]}\t{int(d[2])}\t{",".join(to)}\n')
        for u in to:
            w = wires[d[0], u]; w[0] += 1; w[1] += d[2]
            if fp and 'die' not in (u, d[0]):
                fp.write(f'{d[0]}\t{u}\t{name[g]}\t{" ".join(us[u])}\n')
        bundle[d[0], int(d[2]), ','.join(to)] += 1
    with open(os.path.join(a.out, 'bundles.tsv'), 'w') as o:
        o.write('signals\tfrom\tregister\tto\n')
        for (x, r, to), n in sorted(bundle.items(), key=lambda k: (-k[1], k[0])):
            o.write(f'{n}\t{x}\t{r}\t{to}\n')
    t = [sum(s[i] for s in size.values()) for i in range(7)]
    with open(os.path.join(a.out, 'units.tsv'), 'w') as o:
        o.write('unit\tcells\tffs\tcell_um2\tsram_macros\tsram_bits\trom_macros\trom_bits\n')
        for u, s in [(x[0], size[x[0]]) for x in units] + [('total', t)]:
            o.write(f'{u}\t{s[0]}\t{s[1]}\t{s[2]:.0f}\t' + '\t'.join(map(str, s[3:])) + '\n')
    with open(os.path.join(a.out, 'macros.tsv'), 'w') as o:
        o.write('unit\tmacro\tmodule\tarray\twidth\tdepth\tbits\tports\tone_port\n')
        for r in mrows:
            o.write('\t'.join(r) + '\n')
    with open(os.path.join(a.out, 'wires.tsv'), 'w') as o:
        o.write('from\tto\tsignals\tfrom_register\n')
        for (x, y), w in sorted(wires.items(), key=lambda k: (-k[1][0], k[0])):
            o.write(f'{x}\t{y}\t{w[0]}\t{w[1]}\n')
    print(f'{t[0]} cells, {t[1]} flip-flops, {t[2]:.0f} um2, {t[3]} SRAM macros {t[4]} bits, {t[5]} ROM macros {t[6]} bits; '
          f'{crossing} signals cross between units; {len(nodrv)} loaded nets without a driver (tied to a constant inside another module): {nodrv[:12]}')


if __name__ == '__main__':
    main()
