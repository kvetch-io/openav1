#!/usr/bin/env python3
"""chip_lay_same.py <netlist before> <netlist after> <top> <cells.lib> <work dir>: is a block's netlist after layout the same logic as the one that went in? (K60-297)

A proof, not a simulation. Layout keeps every flip-flop, clock gate and memory under its name and changes what lies between: sizes, buffers, tie cells, the clock tree.
So both netlists are cut there: what a flip-flop, gate or memory puts out is a free input, what it receives (data, enables, addresses AND ITS CLOCK) is an output, beside
the block's ports. The two combinational circuits left must have the same outputs for all inputs: ABC's cec decides it. The set of flip-flops, gates and memories, and the kind
of each but for its drive strength, must be the same too. A clock must be the same function of the clock port and the clock gates' outputs: buffers only.
A clock gate that only the netlist after has must be a copy of one before (the repair clones a gate with too many flip-flops). Its name says of which one; that is only where to
look, not a reason to believe it. Its enable, its clock and any other input are compared with those of the original in the netlist BEFORE, for all inputs, like every other output. Equal
inputs give the two gates' latches the same value in every low half of the clock, so both put out the same clock, and only on that ground the copy's output counts as the
original's: a flip-flop behind the copy then needs the clock it had. A copy with another enable or clock fails the proof; a gate without an original is a difference.
Not covered: whether the wires in the metal are the netlist (OpenROAD's router checks opens and shorts), and whether the netlist before is the RTL
(tools/chip_power.py function). Exit status 0 only if ABC says the networks are equivalent."""
import json
import os
import re
import subprocess
import sys

TC = os.path.expanduser('~/toolchains/tc-chip/oss-cad-suite/bin')


def library(path):
    """{cell: ({output: function}, [inputs], sequential?)} from the liberty file"""
    cells = {}; cell = pin = None; depth = 0
    for l in open(path):
        m = re.match(r'\s*cell\s*\(\s*"?(\w+)"?\s*\)', l)
        if m:
            cell = m[1]; cells[cell] = [{}, [], False]; at = depth
        if cell:
            if re.match(r'\s*(ff|latch|statetable)\s*\(', l) or 'clock_gating_integrated_cell' in l: cells[cell][2] = True
            m = re.match(r'\s*pin\s*\(\s*"?(\w+)"?\s*\)', l)
            if m: pin = m[1]
            m = re.match(r'\s*direction\s*:\s*"?(\w+)', l)
            if m and pin and m[1] == 'input': cells[cell][1].append(pin)
            m = re.match(r'\s*function\s*:\s*"(.*)"', l)
            if m and pin: cells[cell][0][pin] = m[1]
        depth += l.count('{') - l.count('}')
        if cell and depth <= at and '}' in l: cell = pin = None
    return cells


def table(fn, ins):
    """rows of a BLIF table: the inputs for which the function is 1"""
    used = [i for i in ins if re.search(rf'\b{i}\b', fn)]
    e = re.sub(r'\s*\*\s*|\s*&\s*', ' & ', fn).replace('+', '|').replace('!', '~')
    e = re.sub(r"(\w+)'", r'~\1', e); code = compile(e.strip(), fn, 'eval'); r = []
    for k in range(1 << len(used)):
        env = {u: (k >> i) & 1 for i, u in enumerate(used)}
        if eval(code, {}, env) & 1: r.append(''.join(str(env[u]) for u in used))
    return used, r


def flat(nl, top, lib, work, tag):
    """the netlist flat, by yosys: its JSON"""
    macros = sorted(set(re.findall(r'^\s+(c(?:sram|rom)_\d+)\s', open(nl).read(), re.M)))
    s = f'read_liberty -lib {lib}\nread_verilog {nl}\nhierarchy -top {top}\nflatten -noscopeinfo\nopt_clean\nwrite_json {work}/{tag}.json\n'
    if macros: s = f'read_liberty -lib {os.path.dirname(os.path.abspath(lib))}/macros.lib\n' + s
    open(f'{work}/{tag}.ys', 'w').write(s)
    subprocess.run([f'{TC}/yosys', '-q', '-l', f'{work}/{tag}.log', f'{work}/{tag}.ys'], check=True)
    return json.load(open(f'{work}/{tag}.json'))['modules'][top]


def blif(m, cells, tag):
    name = lambda n: n.lstrip('\\').replace('.', '/')
    ins, outs, body, kinds, drv = [], [], [], {}, set(); tabs = {}; twice = []
    net = lambda b: f'n{b}' if isinstance(b, int) else {'0': 'const0', '1': 'const1'}.get(b, 'undriven')
    bus = lambda p, bits: [(p if len(bits) == 1 else f'{p}[{i}]', b) for i, b in enumerate(bits)]
    for p, q in m['ports'].items():
        for n, b in bus(p, q['bits']):
            if q['direction'] == 'input': ins.append(('port ' + n, net(b)))
            else: outs.append(('port ' + n, net(b)))
    for c, q in m['cells'].items():
        t, con = q['type'], q['connections']; n = name(c); k = cells.get(t)
        if re.match(r'(FILL|TAPCELL|ANTENNA)', t): continue
        if k is None or k[2]:                              # a memory, a flip-flop, a clock gate: the cut
            kinds[n] = re.sub(r'_X\d+$', '', t)
            for p, bits in con.items():
                if p in ('VDD', 'VSS'): continue
                for pn, b in bus(p, bits):
                    if q['port_directions'][p] == 'input': outs.append((f'{n} {pn}', net(b)))
                    elif p == 'QN': body.append(f'.names {net(con["Q"][0]) if "Q" in con and con["Q"] else "q_" + n.replace(" ", "")} {net(b)}\n0 1'); drv.add(net(b)); need = 'Q' not in con or not con['Q']
                    else: ins.append((f'{n} {pn}', net(b)))
            if 'QN' in con and con['QN'] and not con.get('Q'): ins.append((f'{n} Q', 'q_' + n.replace(' ', '')))
            elif k and 'Q' in k[0] and not con.get('Q'): ins.append((f'{n} Q', 'q_' + n.replace(' ', '')))
            continue
        for o, fn in k[0].items():
            if not con.get(o): continue
            if (t, o) not in tabs: tabs[t, o] = table(fn, k[1])
            used, rows = tabs[t, o]
            if net(con[o][0]) in drv: twice.append(f'{net(con[o][0])} by {n}')
            body.append(f'.names {" ".join(net(con[u][0]) for u in used)} {net(con[o][0])}' + ''.join(f'\n{r} 1' if r else '\n1' for r in rows)); drv.add(net(con[o][0]))
    if twice: raise SystemExit(f'DIFFERENT: {tag}: {len(twice)} nets with two drivers: ' + ', '.join(twice[:5]))
    return ins, outs, body, kinds, drv


def write(path, order_in, order_out, d):
    """inputs and outputs in the same order and under the same names for both"""
    ins, outs, body, _, drv = d; i, o = dict(ins), dict(outs); s = [f'.model m\n.inputs {" ".join(f"i{k}" for k in range(len(order_in)))}\n.outputs {" ".join(f"o{k}" for k in range(len(order_out)))}\n.names const0\n.names const1\n1']
    done = set(drv) | {'const0', 'const1'}
    for k, n in enumerate(order_in):
        if n in i and i[n] not in done: s.append(f'.names i{k} {i[n]}\n1 1'); done.add(i[n])
        elif n in i: raise SystemExit(f'{path}: {n}: its net {i[n]} has two drivers')
    s += body
    loads = {w for b in body for w in b.split('\n')[0].split()[1:-1]} | set(o.values()); loose = loads - done
    for k, n in enumerate(order_out): s.append(f'.names {o[n]} o{k}\n1 1')
    if loose: s.append(''.join(f'.names {w}\n' for w in sorted(loose)))   # read as 0; reported
    open(path, 'w').write('\n'.join(s) + '\n.end\n')
    return loose


def original(name, before):
    """of which gate before is this one named as a copy? clone_<n>_<name>, also of a copy, also below a module"""
    while True:
        m = re.fullmatch(r'(.*/)?clone_\d+_(.+)', name)
        if not m: return None
        name = (m[1] or '') + m[2]
        if name in before: return name


def pair(da, db):
    """copies of clock gates: their inputs join the comparison against the original's before, their output becomes the original's. Returns {copy: original}"""
    ka, kb = da[3], db[3]; pairs = {}
    for c in sorted(set(kb) - set(ka)):
        o = original(c, ka)
        if o is None or not ka[o].startswith('CLKGATE') or kb[c] != ka[o] or kb.get(o) != ka[o]: continue
        pins = lambda d, n: {k[len(n) + 1:]: v for k, v in d if k.startswith(n + ' ')}
        ia, xa, xb = pins(da[1], o), pins(db[1], c), pins(db[0], c)
        if set(ia) != set(xa) or set(xb) != {'GCK'}: continue
        q = pins(db[0], o).get('GCK')
        if q is None: continue
        for p, w in ia.items(): da[1].append((f'{c} {p}', w))
        db[0].remove((f'{c} GCK', xb['GCK'])); db[2].append(f'.names {q} {xb["GCK"]}\n1 1'); db[4].add(xb['GCK'])
        del kb[c]; pairs[c] = o
    return pairs


def main():
    a, b, top, lib, work = sys.argv[1:6]; os.makedirs(work, exist_ok=True); cells = library(lib)
    da, db = (blif(flat(n, top, lib, work, t), cells, t) for n, t in ((a, 'before'), (b, 'after')))
    pairs = pair(da, db)
    if pairs: print(f'copies of clock gates, each compared with its original: {len(pairs)}: ' + ', '.join(f'{c} of {o}' for c, o in list(pairs.items())[:6]))
    ka, kb = da[3], db[3]; bad = [f'{n}: {ka.get(n)} before, {kb.get(n)} after' for n in sorted(set(ka) | set(kb)) if ka.get(n) != kb.get(n)]
    ia, ib, oa, ob = dict(da[0]), dict(db[0]), dict(da[1]), dict(db[1])
    bad += [f'output {n} in one netlist only' for n in sorted(set(oa) ^ set(ob))]
    if bad: print(f'DIFFERENT: {len(bad)} differences, first: ' + '; '.join(bad[:8])); sys.exit(1)
    oi, oo = sorted(set(ia) | set(ib)), sorted(oa)
    la = write(f'{work}/before.blif', oi, oo, da); lb = write(f'{work}/after.blif', oi, oo, db)
    kinds = {}
    for v in ka.values(): kinds['memories' if v.startswith('cs') or v.startswith('cr') else v] = kinds.get('memories' if v.startswith('cs') or v.startswith('cr') else v, 0) + 1
    print(f'cut at {kinds}; {len(oi)} free inputs, {len(oo)} outputs compared; nets without a driver: {len(la)} before, {len(lb)} after')
    for t, l in (('before', la), ('after', lb)):
        if l:
            nn = json.load(open(f'{work}/{t}.json'))['modules'][top]['netnames']; print(f'  {t}: ' + ' '.join(k for k, v in nn.items() if any(f'n{x}' in l for x in v['bits']))[:400])
    r = subprocess.run([f'{TC}/yosys-abc', '-c', f'cec -n {work}/before.blif {work}/after.blif'], capture_output=True, text=True); t = r.stdout + r.stderr
    open(f'{work}/abc.log', 'w').write(t); eq = 'Networks are equivalent' in t; ok = eq and not la and not lb
    print(' '.join(t.split('\n')[-2:]).strip()[-300:]); print('SAME LOGIC' if ok else 'SAME LOGIC, but nets without a driver in both netlists: a fault of the netlist given, not of the layout' if eq and len(la) == len(lb) else 'NOT SHOWN TO BE THE SAME'); sys.exit(not ok)


if __name__ == '__main__':
    main()
