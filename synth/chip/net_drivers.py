#!/usr/bin/env python3
"""net_drivers.py: no net of a chip netlist may have loads and no driver (K60-273, AV1-19)

  net_drivers.py check <netlist> <liberty>...                          ends with 1 and names the nets if there is one
  net_drivers.py restore <yosys netlist> <netlist> <out> <liberty>...  writes <netlist> with the missing drivers put back, then checks it
  net_drivers.py test                                                  its own cases

OpenROAD flattens the hierarchy when it links yosys' netlist and writes the result back. Two kinds of driver are lost on the way: a
constant becomes a net `zero_` or `one_` that nothing drives, and a sub-block's output port that is a constant or one of the block's own
inputs (`assign row_t[0] = half`) leaves the net outside without a driver; so does such an output of the top itself (K60-297), whose reader is outside: every
output port of the top counts as a load. OpenSTA takes such a net for one that never switches: every
path through it is missing from the reports. bin/chip_synth.sh runs `restore` between the repair and the timing. Each lost net is
followed through yosys' hierarchy to its source and gets an `assign` to that, or a tie cell for a constant (OpenSTA never ends its
link_design on an `assign zero_ = 1'b0`); one that cannot be followed is an error."""
import re
import sys

NAME = re.compile(r"\\(\S+) ?(?:\[(\d+)(?::(\d+))?\])?|(\d+)'([bh])([0-9a-fA-FxzXZ]+)|([A-Za-z_][\w$]*)(?:\s*\[(\d+)(?::(\d+))?\])?")
# the tie cells of the libraries: (cell, output) for 0, for 1
TIES = [(('LOGIC0_X1', 'Z'), ('LOGIC1_X1', 'Z')), (('TIELOx1_ASAP7_75t_R', 'L'), ('TIEHIx1_ASAP7_75t_R', 'H')), (('sky130_fd_sc_hd__conb_1', 'LO'), ('sky130_fd_sc_hd__conb_1', 'HI')),
        (('sg13g2_tielo', 'L_LO'), ('sg13g2_tiehi', 'L_HI')), (('gf180mcu_fd_sc_mcu9t5v0__tiel', 'ZN'), ('gf180mcu_fd_sc_mcu9t5v0__tieh', 'Z'))]
CONST = re.compile(r'(?:^|/)(one|zero)_$')


def liberty_outputs(files):
    """{(cell, pin)} of the output pins"""
    out = set()
    for f in files:
        cell = pin = None
        for l in open(f):
            m = re.match(r'\s*(cell|pin|bus)\s*\(\s*"?([\w.\[\]]+)"?\s*\)', l)
            if m:
                if m[1] == 'cell':
                    cell = m[2]
                else:
                    pin = m[2].split('[')[0]
            m = re.search(r'\bdirection\s*:\s*"?(output|inout)', l)
            if m:
                out.add((cell, pin))
    if not out:
        sys.exit('net_drivers: no output pin in the liberty files')
    return out


def names(text, bus=()):
    """the nets of a pin's connection as written, `a/b[3]`; parts of a bus one by one, constants left out. bus: the declared buses of flattened blocks; the name `\\a/b[3] ` beside
    the bus `\\a/b ` is not its bit 3 and comes out as `a/b[3] (not the bus's)`"""
    for m in NAME.finditer(text):
        n, a, b = (m[1], m[2], m[3]) if m[1] else (m[7], m[8], m[9])
        if n is None:
            continue
        q = re.fullmatch(r'(.*)\[\d+\]', n)
        if q and q[1] in bus: n += " (not the bus's)"
        if b is not None:
            for i in range(min(int(a), int(b)), max(int(a), int(b)) + 1):
                yield f'{n}[{i}]'
        else:
            yield n if a is None else f'{n}[{a}]'


def undriven(netlist, outputs):
    """a flat netlist as OpenROAD writes it -> [nets with a load and without a driver], one load of each"""
    driven, used, inputs, bus, flat = set(), {}, set(), {}, buses(netlist)
    cell = inst = pin = None; cells = {c for c, _ in outputs}; modules = 0; unknown = set()
    for l in open(netlist):
        s = l.strip()
        if s.startswith(('wire ', 'module ', 'endmodule', '//')) or not s:
            modules += s.startswith('module '); continue
        m = re.match(r'(input|output|inout) (?:\[(\d+):(\d+)\] )?(\S+?) ?;', s)
        if m:
            n = m[4].lstrip('\\'); bits = [n] if m[2] is None else [n] + [f'{n}[{i}]' for i in range(min(int(m[2]), int(m[3])), max(int(m[2]), int(m[3])) + 1)]
            if m[1] == 'input':
                driven.update(bits)
            if m[2] is not None:
                bus[n] = bits[1:]
            if m[1] == 'output':        # what reads a port of the top is outside
                used.update((b, ('port', n, '')) for b in bits[m[2] is not None:] if b not in used)
            continue
        if s.startswith('assign '):
            a, b = s[7:].split(' = '); driven.update(names(a, flat)); used.update((n, ('assign', a, '')) for n in names(b, flat) if n not in used); continue
        m = re.match(r'(\w+) (\\\S+ |[\w$]+)\s*\(', s)
        if m:
            cell, inst, pin = m[1], m[2], None; s = s[m.end():]
            if cell not in cells:
                unknown.add(cell)
        for i, part in enumerate(re.split(r'\.(\w+)\s*\(', s)):
            if i % 2:
                pin = part; continue
            if pin is None:
                continue
            if (cell, pin) in outputs:
                driven.update(names(part, flat))
            else:
                for n in names(part, flat):
                    if n not in used:
                        used[n] = (cell, inst.strip().lstrip('\\'), pin)
    for n, bits in bus.items():        # a bus driven whole
        if n in driven:
            driven.update(bits)
    if modules != 1:
        sys.exit(f'net_drivers: {netlist} has {modules} modules, a flat one is expected')
    if any(not re.match(r'(FILLCELL|TAPCELL|ANTENNA)', c) for c in unknown):
        sys.exit(f'net_drivers: cells without an output in the liberty files: {sorted(unknown)[:8]}')
    for n, bits in bus.items():        # a port used whole
        if n in used and all(b in driven for b in bits):
            driven.add(n)
    return {n: u for n, u in used.items() if n not in driven}, driven


class Module:
    def __init__(self, text):
        self.width, self.dir, self.assign, self.inst, self.out = {}, {}, {}, {}, {}
        for s in re.split(r';\s*\n', text):
            s = s.strip()
            m = re.match(r'(input|output|inout|wire) (?:\[(\d+):(\d+)\] )?(\\\S+|\S+)$', s)
            if m:
                n = m[4].lstrip('\\'); self.width[n] = None if m[2] is None else (int(m[2]), int(m[3]))
                if m[1] != 'wire':
                    self.dir[n] = m[1]
                continue
            m = re.match(r'assign (.*?) = (.*)$', s, re.S)
            if m:
                a, b = self.bits(m[1]), self.bits(m[2])
                if len(a) != len(b):
                    sys.exit(f'net_drivers: {s[:200]}: {len(a)} bits on the left, {len(b)} on the right')
                self.assign.update(zip(a, b)); continue
            m = re.match(r'(\\\S+|[\w$]+) +(\\\S+|[\w$]+) +\((.*)\)$', s, re.S)
            if m and not s.startswith('module '):
                self.inst[m[2].lstrip('\\')] = (m[1].lstrip('\\'), m[3])

    def bits(self, text):
        """most significant first; a constant bit is '0', '1' or 'x'"""
        r = []
        for m in NAME.finditer(text):
            if m[4]:
                w = int(m[4]); v = ''.join(c if m[5] == 'b' else 'xxxx' if c in 'xzXZ' else f'{int(c, 16):04b}' for c in m[6]).replace('z', 'x'); r += list(v.rjust(w, '0')[-w:]); continue
            n, a, b = (m[1], m[2], m[3]) if m[1] else (m[7], m[8], m[9])
            if a is not None:
                a, b = int(a), int(a if b is None else b); r += [(n, i) for i in range(a, b - 1 if b <= a else b + 1, -1 if b <= a else 1)]
            elif self.width.get(n) is None:
                r.append((n, None))
            else:
                a, b = self.width[n]; r += [(n, i) for i in range(a, b - 1 if b <= a else b + 1, -1 if b <= a else 1)]
        return r

    def ports(self, inst):
        """port -> its bits here"""
        if inst not in self.out:
            self.out[inst] = {(m[1] or m[2]): self.bits(m[3]) for m in re.finditer(r'\.(?:\\(\S+) |([\w$]+))\s*\((.*?)\)(?=,\s*\.|\s*$)', self.inst[inst][1], re.S)}
        return self.out[inst]


class Design:
    def __init__(self, path):
        self.text = open(path).read(); self.at = {m[1].lstrip('\\'): m.start() for m in re.finditer(r'^module (\\\S+|\w+)', self.text, re.M)}; self.mods = {}
        kids = {m[1].lstrip('\\') for m in re.finditer(r'^  (\\\S+|[\w$]+) +(?:\\\S+|[\w$]+) +\($', self.text, re.M)}; tops = [m for m in self.at if m not in kids]
        if len(tops) != 1:
            sys.exit(f'net_drivers: {path}: tops {tops[:5]}')
        self.top = tops[0]

    def mod(self, name):
        if name not in self.mods:
            i = self.at[name]; self.mods[name] = Module(self.text[i:self.text.index('\nendmodule', i) + 1])
        return self.mods[name]

    def source(self, net):
        """a flat net name -> (the names of the same net on the way to its driver, or the constant '0', '1', 'x')"""
        *path, last = net.split('/'); chain = [self.top]
        for p in path:
            chain.append(self.mod(chain[-1]).inst[p][0])
        m = self.mod(chain[-1]); q = re.fullmatch(r'(.*)\[(\d+)\]', last)
        bit = (last, None) if last in m.width else (q[1], int(q[2]))
        if bit[0] not in m.width:
            sys.exit(f'net_drivers: {net}: not in the yosys netlist')
        seen = []
        for _ in range(1000):
            m = self.mod(chain[-1]); seen.append('/'.join([*path, bit[0]]) + ('' if bit[1] is None else f'[{bit[1]}]'))
            if bit in m.assign:
                bit = m.assign[bit]
                if isinstance(bit, str):
                    return seen, bit
                continue
            if m.dir.get(bit[0]) == 'input':
                if not path:
                    return seen, None
                inst = path.pop(); chain.pop(); up = self.mod(chain[-1]).ports(inst); port = m.width[bit[0]]
                conn = up[bit[0]]; bit = conn[0 if port is None else abs(port[0] - bit[1])]
                if isinstance(bit, str):
                    return seen, bit
                continue
            for i, (t, conns) in m.inst.items():
                if t not in self.at or bit[0] not in conns:
                    continue
                child = self.mod(t); hit = next(((p, k) for p, b in m.ports(i).items() if child.dir.get(p) == 'output' and bit in b for k in [b.index(bit)]), None)
                if hit:
                    w = child.width[hit[0]]; path.append(i); chain.append(t); bit = (hit[0], None if w is None else w[0] - hit[1] if w[0] >= w[1] else w[0] + hit[1]); break
            else:
                return seen, None          # a cell of this module drives it
        sys.exit(f'net_drivers: {net}: a loop')


def buses(netlist):
    """the escaped names that the netlist declares as buses: since OpenROAD writes a flattened block's buses so (`wire [26:0] \\u_pal/cc_n ;`), a bit of one is `\\u_pal/cc_n [11]`"""
    return {m[1] for m in re.finditer(r'^\s*(?:wire|input|output|inout)\s*\[-?\d+:-?\d+\]\s*\\(\S+)', open(netlist).read(), re.M)}


def written(net, bus=()):
    """as Verilog; the nets of the top module are buses there. Those of a flattened block are names with the bit in them, unless the netlist declares the bus: the bit stands
    after the escaped name's blank then. `\\a/b[3] ` beside a bus `\\a/b ` is another net, a new one, and the bit stays without its driver (K60-297)"""
    m = re.fullmatch(r'(.*)(\[\d+\])', net)
    if m and m[1] in bus: return f'\\{m[1]} {m[2]}'
    return net if '/' not in net and re.fullmatch(r'[A-Za-z_]\w*(\[\d+\])?', net) else f'\\{net} '


def check(netlist, outputs):
    un, _ = undriven(netlist, outputs)
    if un:
        print(f'net_drivers: {len(un)} nets of {netlist} have loads and no driver:')
        for n, u in list(un.items())[:20]:
            print(f'  {n}   load {" ".join(u)}')
        sys.exit(1)
    print(f'net_drivers: {netlist}: every net with a load has a driver')


def restore(yosys, netlist, out, outputs):
    un, driven = undriven(netlist, outputs); d = None; bus = buses(netlist); new, bad, kinds = [], [], {'constant net': 0, 'port that is a constant': 0, 'port that is an input': 0}
    for n in un:
        m = CONST.search(n)
        if m:
            new.append((n, int(m[1] == 'one'))); kinds['constant net'] += 1; continue
        d = d or Design(yosys); seen, c = d.source(n)
        if c in ('0', '1', 'x'):
            new.append((n, int(c == '1'))); kinds['port that is a constant'] += 1; continue
        src = next((s for s in seen[1:] if s in driven), None)
        if src is None:
            bad.append((n, seen)); continue
        new.append((n, written(src, bus))); kinds['port that is an input'] += 1
    for n, s in bad:
        print(f'net_drivers: {n}: followed to {s[-1]}, which nothing drives in {netlist} either')
    if bad:
        sys.exit(1)
    ties = next((t for t in TIES if t[0] in outputs and t[1] in outputs), None)
    if not ties and any(isinstance(s, int) for _, s in new):
        sys.exit('net_drivers: no tie cell known in this library')
    first = max([int(x) for x in re.findall(r'\brestored_tie_(\d+)\b', open(netlist).read())], default=-1) + 1        # a file restored before has some already: go on counting
    with open(netlist) as f, open(out, 'w') as g:
        for l in f:
            if l.startswith('endmodule'):
                for i, (n, s) in enumerate(new):
                    g.write(f' {ties[s][0]} restored_tie_{first + i} (.{ties[s][1]}({written(n, bus)}));\n' if isinstance(s, int) else f' assign {written(n, bus)} = {s};\n')
            g.write(l)
    print(f'net_drivers: {len(new)} drivers put back: ' + ', '.join(f'{v} {k}' for k, v in kinds.items()))
    for n, s in new:
        if not CONST.search(n):
            print(f'  {n} = {s}')
    check(out, outputs)


def test():
    """a small design as yosys writes it and as OpenROAD writes it back; every kind of lost driver, and nets that are in order"""
    import contextlib
    import io
    import os
    import tempfile
    lib = 'cell (BUF_X1) {\n pin (A) {\n direction : input;\n }\n pin (Z) {\n direction : output;\n }\n}\n' + ''.join(f'cell ({c}) {{\n pin (Z) {{\n direction : output;\n }}\n}}\n' for c in ('LOGIC0_X1', 'LOGIC1_X1'))
    ys = '''module sub(i, k, t);
  input i;
  wire i;
  output k;
  wire k;
  output t;
  wire t;
  assign k = 1'h1;
  assign t = i;
endmodule
module top(a, ready, bus, thru, y, z);
  input a;
  wire a;
  output ready;
  wire ready;
  output [2:0] bus;
  wire [2:0] bus;
  output thru;
  wire thru;
  output y;
  wire y;
  output z;
  wire z;
  wire k;
  wire t;
  assign ready = 1'h1;
  assign bus[2:1] = 2'h2;
  assign thru = a;
  BUF_X1 _0_ (
    .A(a),
    .Z(bus[0])
  );
  BUF_X1 _1_ (
    .A(k),
    .Z(y)
  );
  BUF_X1 _2_ (
    .A(t),
    .Z(z)
  );
  sub u (
    .i(a),
    .k(k),
    .t(t)
  );
endmodule
'''
    head = 'module top (a,\n    ready,\n    bus,\n    thru,\n    y,\n    z);\n input a;\n output ready;\n output [2:0] bus;\n output thru;\n output y;\n output z;\n\n'
    cells = ' BUF_X1 _0_ (.A(a),\n    .Z(bus[0]));\n BUF_X1 _1_ (.A(k),\n    .Z(y));\n BUF_X1 _2_ (.A(t),\n    .Z(z));\n'
    lost = {'ready': 1, 'bus[1]': 0, 'bus[2]': 1, 'thru': 'a', 'k': 1, 't': 'a'}; bad = 0
    with tempfile.TemporaryDirectory() as w:
        f = lambda n: os.path.join(w, n)
        for n, text in (('l.lib', lib), ('y.v', ys), ('n.v', head + cells + 'endmodule\n'), ('whole.v', head + cells.replace('.Z(bus[0])', '.Z(q)') + ' assign bus = {q, q, q};\nendmodule\n')):
            open(f(n), 'w').write(text)
        out = liberty_outputs([f('l.lib')])
        def ok(what, right):
            nonlocal bad
            bad += not right; print('ok   ' if right else 'BAD  ', what)
        ok('every lost driver is seen, those of the top\'s ports too', set(undriven(f('n.v'), out)[0]) == set(lost))
        ok('a port driven as a whole bus is not one', not any(n.startswith('bus') for n in undriven(f('whole.v'), out)[0]))
        with contextlib.redirect_stdout(io.StringIO()):
            restore(f('y.v'), f('n.v'), f('o.v'), out)
        o = open(f('o.v')).read()
        for n, v in lost.items():
            ok(f'{n} = {v}', f' assign {n} = {v};' in o if isinstance(v, str) else re.search(rf'LOGIC{v}_X1 restored_tie_\d+ \(\.Z\({re.escape(n)}\)\);', o) is not None)
        # once more on its own result with one driver lost again: the new tie cell has a name of its own
        open(f('p.v'), 'w').write(re.sub(r' LOGIC1_X1 restored_tie_\d+ \(\.Z\(k\)\);\n', '', o))
        with contextlib.redirect_stdout(io.StringIO()):
            restore(f('y.v'), f('p.v'), f('p2.v'), out)
        t = re.findall(r'restored_tie_\d+', open(f('p2.v')).read()); ok('a file restored before: no name twice', len(t) == len(set(t)) == len(re.findall(r'restored_tie_\d+', o)))
        # a bus of a flattened block, declared as a bus: the driver must be on its bit, not on a new net of that name; and a bit written as a name stays one
        for what, decl, bit in (('a declared bus', ' wire [3:0] \\\\u/c ;\n', '\\\\u/c [3]'), ('a name with the bit in it', ' wire \\\\u/c[3] ;\n', '\\\\u/c[3] ')):
            decl, bit = decl.replace('\\\\', '\\'), bit.replace('\\\\', '\\'); open(f('b.v'), 'w').write(decl)
            ok(f'the driver of a bit of {what}', written('u/c[3]', buses(f('b.v'))) == bit)
        n2 = 'module top (y);\n output y;\n wire [3:0] \\u/c ;\n BUF_X1 _0_ (.A(\\u/c [3]),\n    .Z(y));\n LOGIC1_X1 t (.Z(%s));\nendmodule\n'
        for what, z, lost2 in (('a driver on the bit of a bus is one', '\\u/c [3]', set()), ("a driver on a net named like the bit is none", '\\u/c[3] ', {'u/c[3]'})):
            open(f('c.v'), 'w').write(n2 % z); ok(what, set(undriven(f('c.v'), out)[0]) == lost2)
    return bad


if __name__ == '__main__':
    if sys.argv[1:] == ['test']:
        sys.exit(bool(test()))
    if len(sys.argv) > 3 and sys.argv[1] == 'check':
        check(sys.argv[2], liberty_outputs(sys.argv[3:]))
    elif len(sys.argv) > 5 and sys.argv[1] == 'restore':
        restore(sys.argv[2], sys.argv[3], sys.argv[4], liberty_outputs(sys.argv[5:]))
    else:
        sys.exit(__doc__)
