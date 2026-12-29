#!/usr/bin/env python3
"""chip_sums_check.py: are the sums of a chip netlist those of the RTL? (K60-288, docs/chip-memories.md)

  chip_sums_check.py <design.json> [--step alumacc] [--list]   every sum of a design (write_json just before the step; default: alumacc, which merges sums in bin/chip_synth.sh), before
                                                               the step against after
  chip_sums_check.py --test                                    the flow's permanent test: 1639 + (s - 1) * 3 + t and its relatives through alumacc; and through arith_tree, which the flow
                                                               no longer has because the pinned yosys' makes some of them wrong: the check has to find those
  chip_sums_check.py --random N [--seed S]                     N small random expressions (products up to 7 x 7 bits, sums, comparisons, signed and unsigned) through booth and alumacc,
                                                               each step against the one before by yosys' SAT solver

For the sums a proof, not a simulation: a word is a polynomial of its bits modulo 2^width, with every bit 0 or 1; the cells are rewritten exactly, from the result back to
the inputs. Such a polynomial is unique, so the same one is the same function. WRONG is what a choice of inputs shows to be different; a sum with neither proof nor
counterexample is named and counted as NOT DECIDED. Exit status 0 only if none is wrong and none undecided."""
import argparse
import collections
import glob
import json
import os
import random
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TC = os.path.expanduser('~/toolchains/tc-chip/oss-cad-suite/bin')
SUM = ('$add', '$sub', '$mul', '$neg', '$alu', '$macc', '$macc_v2')
val = lambda p: int(p.replace('x', '0').replace('z', '0'), 2) if isinstance(p, str) else p


class Undecided(Exception):
    def __init__(self, text, word=()):
        super().__init__(text); self.word = word          # the word that is not used as a whole


def yosys(args, cmd, cwd=None):
    r = subprocess.run([f'{TC}/yosys', '-q', *args, '-p', cmd], capture_output=True, text=True, cwd=cwd)
    if r.returncode:
        sys.exit(f'chip_sums_check: yosys: {cmd[:200]}\n{(r.stdout + r.stderr)[-1500:]}')


def groups(design):
    """the sums of each module that feed one another, each group a module of its own; equal ones once. What another cell or a port reads of a group is an output of it,
    so the step sees the same fanouts as in the design"""
    seen, count, where = {}, collections.Counter(), {}
    for mn, m in design['modules'].items():
        cells = {n: c for n, c in m['cells'].items() if c['type'] in SUM}
        if not cells:
            continue
        drv = {}
        for n, c in cells.items():
            for p in ('Y', 'X', 'CO'):
                for b in c['connections'].get(p, []):
                    drv[b] = n
        par = {n: n for n in cells}

        def find(x):
            while par[x] != x:
                par[x] = par[par[x]]; x = par[x]
            return x
        out = {b for p in m['ports'].values() if p['direction'] != 'input' for b in p['bits']}
        for n, c in m['cells'].items():
            for p, bs in c['connections'].items():
                if n in cells and p in ('Y', 'X', 'CO'):
                    continue
                for b in bs:
                    if b in drv:
                        if n in cells:
                            par[find(n)] = find(drv[b])
                        elif isinstance(b, int):
                            out.add(b)
        g = collections.defaultdict(list)
        for n in cells:
            g[find(n)].append(n)
        for ns in g.values():
            num, ids = {}, lambda b: b if isinstance(b, str) else num.setdefault(b, len(num) + 2)
            cs = {f'c{k}': {'hide_name': 0, 'type': cells[n]['type'], 'parameters': cells[n]['parameters'], 'attributes': {}, 'port_directions': cells[n]['port_directions'],
                            'connections': {p: [ids(b) for b in bs] for p, bs in sorted(cells[n]['connections'].items())}} for k, n in enumerate(ns)}
            driven = {ids(b) for n in ns for p in ('Y', 'X', 'CO') for b in cells[n]['connections'].get(p, []) if isinstance(b, int)}
            i = [x for x in num.values() if x not in driven]; o = [ids(b) for b in num.copy() if num[b] in driven and b in out]
            nets = {f'{w}{k}': {'hide_name': 0, 'bits': c['connections'][p], 'attributes': {}} for k, c in enumerate(cs.values()) for w, p in (('y', 'Y'), ('x', 'X'), ('z', 'CO')) if p in c['connections']}
            ports = {k: {'direction': d, 'bits': b} for k, d, b in (('i', 'input', i), ('o', 'output', o)) if b}
            mod = {'attributes': {}, 'ports': ports, 'cells': cs, 'netnames': {**{k: {'hide_name': 0, 'bits': p['bits'], 'attributes': {}} for k, p in ports.items()}, **nets}}
            key = json.dumps(mod, sort_keys=True); seen.setdefault(key, f'g{len(seen)}'); count[seen[key]] += 1
            where.setdefault(seen[key], []).append((mn, ns[0], next((cells[n]['attributes'].get('src', '') for n in ns if cells[n]['attributes'].get('src')), '')))
    return {n: json.loads(k) for k, n in seen.items()}, count, where


def named(m):
    """the bits of a module by name, so that before and after can be compared (y<k>: the result of cell k; x, z: its X and CO)"""
    nm = {}
    for w, n in sorted(m['netnames'].items(), key=lambda x: (not re.fullmatch(r'[io]|[xyz]\d+', x[0]), x[0])):
        for k, b in enumerate(n['bits']):
            nm.setdefault(b, (w, k) if re.fullmatch(r'[io]|[xyz]\d+', w) else ('new', w, k))
    f = lambda b: b if isinstance(b, str) else nm.get(b, ('new', b))
    return {n: dict(type=c['type'], p={k: val(v) for k, v in c['parameters'].items()}, c={p: [f(b) for b in bs] for p, bs in c['connections'].items()}) for n, c in m['cells'].items()}, f


def add(P, mono, c, mod):
    mono = frozenset(b for b in mono if b != '1')
    if c % mod and not any(isinstance(b, str) for b in mono):       # (0; an x counts as 0, before and after alike)
        v = (P.get(mono, 0) + c) % mod
        if v:
            P[mono] = v
        else:
            P.pop(mono, None)


def word(bits, signed):
    return [(b, -(1 << i) if signed and i == len(bits) - 1 else 1 << i) for i, b in enumerate(bits)]


def linear(c, w):
    """a sum cell as terms (sign, word, word or None), or None"""
    t, p, x = c['type'], c['p'], c['c']
    if t in ('$add', '$sub', '$alu'):
        s = p['A_SIGNED'] and p['B_SIGNED']; neg = t == '$sub'; more = []
        if t == '$alu':
            if x['BI'] not in (['0'], ['1']):
                return None
            neg = x['BI'] == ['1']; more = [(1, [(x['CI'][0], 1), ('1', -int(neg))], None)]        # (~B = -B - 1)
        return [(1, word(x['A'], s), None), (-1 if neg else 1, word(x['B'], s), None), *more]
    if t == '$mul':
        s = p['A_SIGNED'] and p['B_SIGNED']; return [(1, word(x['A'], s), word(x['B'], s))]
    if t == '$neg':
        return [(-1, word(x['A'], p['A_SIGNED']), None)]
    if t == '$macc_v2':
        r = []
        def cut(name, n):
            o, pos = [], 0
            for k in range(n):
                wd = p[f'{name}_WIDTHS'] >> 16 * k & 0xffff; o.append(word(x[name][pos:pos + wd], p[f'{name}_SIGNED'] >> k & 1)); pos += wd
            return o
        a, b, cc = cut('A', p['NPRODUCTS']), cut('B', p['NPRODUCTS']), cut('C', p['NADDENDS'])
        r += [(-1 if p['PRODUCT_NEGATED'] >> k & 1 else 1, a[k], b[k]) for k in range(len(a))]
        return r + [(-1 if p['ADDEND_NEGATED'] >> k & 1 else 1, cc[k], None) for k in range(len(cc))]
    return None


def span(L):
    """the smallest and the largest value the terms of a sum allow"""
    def of(w):
        return sum(k for b, k in w if b == '1' or not isinstance(b, str) and k < 0), sum(k for b, k in w if b == '1' or not isinstance(b, str) and k > 0)
    lo = hi = 0
    for s, a, b in L:
        v = [x * y * s for x in of(a) for y in (of(b) if b else (1,))]; lo += min(v); hi += max(v)
    return lo, hi


def poly(target, cells, stop):
    """the word as a polynomial of the bits in stop (and of inputs), modulo 2^len(target)"""
    mod = 1 << len(target); P = {}
    for i, b in enumerate(target):
        add(P, [b], 1 << i, mod)
    drv = {b: n for n, c in cells.items() for p in ('Y', 'X') for b in c['c'].get(p, []) if not isinstance(b, str)}
    # the cells in the target's cone, users before drivers
    order, state = [], {}
    def visit(n):
        st = [(n, 0)]
        while st:
            n, ph = st.pop()
            if ph:
                order.append(n); continue
            if n in state:
                continue
            state[n] = 1; st.append((n, 1))
            for p, bs in cells[n]['c'].items():
                if p not in ('Y', 'X', 'CO'):
                    st += [(drv[b], 0) for b in bs if b in drv and b not in stop and drv[b] not in state]
    for b in target:
        if b in drv:
            visit(drv[b])
    for n in reversed(order):
        c = cells[n]; x, t = c['c'], c['type']; ys = x['Y']
        used = {b for m in P for b in m}
        if not used & (set(ys) | set(x.get('X', [])) if t == '$fa' else set(ys)):
            continue
        if t in ('$and', '$xor', '$not', '$or', '$pos'):
            wd = len(ys); sg = c['p'].get('A_SIGNED', 0) and c['p'].get('B_SIGNED', 1); ext = lambda v: (v + [v[-1] if sg else '0'] * wd)[:wd]
            A = ext(x['A']); B = ext(x['B']) if 'B' in x else None; sub = {}
            for i, y in enumerate(ys):
                a = A[i]; b = B[i] if B else None
                sub[y] = {'$and': [([a, b], 1)], '$or': [([a], 1), ([b], 1), ([a, b], -1)], '$xor': [([a], 1), ([b], 1), ([a, b], -2)], '$not': [([], 1), ([a], -1)], '$pos': [([a], 1)]}[t]
            for m in [m for m in P if any(b in sub for b in m)]:
                k = P.pop(m); terms = [(m - sub.keys(), k)]
                for y in m & sub.keys():
                    terms = [(q | set(s), k0 * k1) for q, k0 in terms for s, k1 in sub[y]]
                for q, k0 in terms:
                    add(P, q, k0, mod)
        elif t == '$fa':
            for i, y in enumerate(ys):
                k = P.pop(frozenset([y]), 0); kx = P.pop(frozenset([x['X'][i]]), 0)
                if kx != 2 * k % mod:
                    raise Undecided(f'{n}: carry with weight {kx}, sum with {k}', ys)
                for q in 'ABC':
                    add(P, [x[q][i]], k, mod)
        else:
            L = linear(c, len(ys))
            if L is None:
                raise Undecided(f'{n}: {t}', ys)
            w, k = len(ys), P.pop(frozenset([ys[0]]), 0); lo, hi = span(L); signed = False
            for i, y in enumerate(ys[1:], 1):
                q = P.pop(frozenset([y]), 0)
                if i == w - 1 and q == -(k << i) % mod and q != (k << i) % mod:
                    signed = True
                elif q != (k << i) % mod:
                    raise Undecided(f'{n}: a part of the sum', ys)
            # a sum used in a wider one, extended by zeros or by its sign: only where its value fits its bits is it that value
            if (k << w) % mod and not (-(1 << w - 1) <= lo and hi < 1 << w - 1 if signed else 0 <= lo and hi < 1 << w):
                raise Undecided(f'{n}: a sum of {w} bits in one of {len(target)}, from {lo} to {hi}', ys)
            for s, a, b in L:
                for ab, ka in a:
                    for bb, kb in (b or [('1', 1)]):
                        add(P, [ab, bb], s * k * ka * kb, mod)
        if any(b in m for m in P for b in (*ys, *(x.get('X', []) if t == '$fa' else [])) if not isinstance(b, str)):
            raise Undecided(f'{n}: a bit of it in a product', ys)
    return P


def value(target, cells, stop, inp):
    """the word as a number for one choice of the bits in stop and of the inputs (inp: bit -> 0 or 1)"""
    drv = {b: (n, p, i) for n, c in cells.items() for p in ('Y', 'X') for i, b in enumerate(c['c'].get(p, [])) if not isinstance(b, str)}; memo = {}
    sys.setrecursionlimit(100000)

    def bit(b):
        if isinstance(b, str):
            return int(b == '1')
        if b in stop or b not in drv:
            return inp(b)
        n, p, i = drv[b]
        if n not in memo:
            c = cells[n]; x, t = c['c'], c['type']; w = len(x['Y']); sg = c['p'].get('A_SIGNED', 0) and c['p'].get('B_SIGNED', 1)
            num = lambda q: sum(bit(v) << k for k, v in enumerate(q)); sn = lambda q: num(q) - (bit(q[-1]) << len(q) if sg else 0)
            if t == '$fa':
                a, bb, d = num(x['A']), num(x['B']), num(x['C']); memo[n] = {'Y': a ^ bb ^ d, 'X': a & bb | a & d | bb & d}
            elif t in ('$and', '$or', '$xor', '$not', '$pos'):
                a, bb = sn(x['A']), sn(x['B']) if 'B' in x else 0; memo[n] = {'Y': {'$and': a & bb, '$or': a | bb, '$xor': a ^ bb, '$not': ~a, '$pos': a}[t]}
            else:
                L = linear(c, w)
                if L is None:
                    raise Undecided(t)
                memo[n] = {'Y': sum(s * sum(bit(v) * k for v, k in a) * (sum(bit(v) * k for v, k in b) if b else 1) for s, a, b in L)}
        return memo[n][p] >> i & 1
    return sum(bit(b) << i for i, b in enumerate(target))


def differs(y, drvA, drvB, keep):
    """a counterexample: the proof that a sum is wrong"""
    rnd = random.Random(1)
    for k in range(300):
        v = {}; inp = lambda b: v.setdefault(b, rnd.random() < (.5, .1, .9)[k % 3]) + 0
        if value(y, drvA, keep, inp) != value(y, drvB, keep, inp):
            return True
    return False


def check(before, after):
    """-> list of (cell, verdict, note) for each sum the step has replaced"""
    A, f = named(before); B, _ = named(after); res = []
    gone = [n for n, c in A.items() if B.get(n) != c]
    keep = {b for n, c in A.items() if n not in gone for p in ('Y', 'X', 'CO') for b in c['c'].get(p, [])}
    drvA = {n: c for n, c in A.items() if n in gone}; drvB = {n: c for n, c in B.items() if n not in A or n in gone}
    made = {b for c in drvB.values() for p in ('Y', 'X') for b in c['c'].get(p, [])}
    outs = {f(b) for b in before['ports'].get('o', {}).get('bits', [])}
    readers = {b for n, c in A.items() if n not in gone for p, bs in c['c'].items() if p not in ('Y', 'X', 'CO') for b in bs}
    # a replaced sum whose word is still there is compared for itself; the others may take that word as given (there are no loops)
    words = {b for n in gone if set(A[n]['c']['Y']) & made for b in A[n]['c']['Y']}
    for n in gone:
        y = A[n]['c']['Y']; cut = keep | words - set(y)
        if not set(y) & made:
            if set(y) & (outs | readers):
                res.append((n, 'WRONG', 'its result is read and has no driver'))
            continue
        # the same polynomial over any set of words given is a proof; a different one is not, as those words may depend on one another: wrong is what a choice of inputs shows
        note, ok = '', False
        both = {b for c in A.values() for p in ('Y', 'X') for b in c['c'].get(p, [])} & {b for c in B.values() for p in ('Y', 'X') for b in c['c'].get(p, [])} - set(y)
        def attempt(stop, ca, cb):
            a, b = poly(y, ca, stop), poly(y, cb, stop)
            d = {m: (b.get(m, 0) - a.get(m, 0)) % (1 << len(y)) for m in a.keys() | b.keys() if a.get(m, 0) != b.get(m, 0)}
            return a == b, f'{len(y)} bits, ' + (f'too high by {d[frozenset()]} always' if list(d) == [frozenset()] else f'{len(d)} terms differ')
        try:
            ok, note = attempt(cut, drvA, drvB)
        except Undecided as e:
            note = str(e)
        stop = set()                    # then from the inputs, with a word taken as given only where it is not used as a whole
        while not ok:
            try:
                ok, note = attempt(stop, A, B); break
            except Undecided as e:
                new = {b for b in e.word if b in both} - stop; note = str(e)
                if not new:
                    break
                stop |= new
        try:
            res.append((n, 'ok', '') if ok else (n, 'WRONG', note) if differs(y, A, B, set()) else (n, 'NOT DECIDED', note))
        except Undecided:
            res.append((n, 'NOT DECIDED', note))
    return res


def run(design, step, listing=False):
    gs, count, where = groups(design)
    with tempfile.TemporaryDirectory(dir=os.path.expanduser('~/chip')) as t:
        json.dump({'creator': 'chip_sums_check', 'modules': gs}, open(f'{t}/a.json', 'w'))
        yosys([], f"read_json {t}/a.json; {step}; write_json {t}/b.json")
        after = json.load(open(f'{t}/b.json'))['modules']
    tot = collections.Counter(); uniq = collections.Counter(); per = collections.Counter(); lines = []; touched = 0
    for g, m in gs.items():
        r = check(m, after[g]); touched += count[g] if r else 0
        for n, v, note in r:
            tot[v] += count[g]; uniq[v] += 1
            if v != 'ok':
                for mn, cell, src in where[g]:
                    per[(v, mn.split('$')[0])] += 1
                lines.append(f"{v:12} x{count[g]:<4} {where[g][0][0][:80]} {n} of the group at {os.path.basename(src.split('|')[0])}: {note}")
    print(f"{step}: {sum(count.values())} groups of sums ({len(gs)} different), {touched} touched; sums made: {sum(tot.values())} ({sum(uniq.values())} different): "
          f"{tot['ok']} right, {tot['WRONG']} WRONG, {tot['NOT DECIDED']} NOT DECIDED")
    for (v, mn), k in sorted(per.items(), key=lambda x: -x[1]):
        print(f'  {v:12} {k:5} {mn}')
    if listing:
        print('\n'.join(lines))
    return tot


# (the text of a sum of a, b: 3 bits, c, d: 5 bits, unsigned, e = c + d: 5 bits; does the pinned yosys' arith_tree make it wrong? None: not asked)
# (these answers go with the pin, 30d62572e: a1e8a7307 and 8660eeb61 have repaired both faults upstream)
TESTS = [("12'(1639 + (int'(a) - 1) * 3 + int'(b))", True), ("12'(int'(c) + (int'(a) - 4) * (int'(b) - 4))", None), ("12'(int'(c) - (int'(a) - 4) * (int'(b) - 4) + int'(d))", False),
         ("12'(signed'(a) * signed'(b) + signed'(c))", True), ("6'(signed'(a) * signed'(b) + signed'(c))", False), ("16'(signed'(a) * signed'(b) + signed'(c) * signed'(d) - 5)", True),
         ("12'(a * b + c + d)", False), ("12'(signed'(c) * 5 - signed'(d) * 7 + signed'(a))", None), ("8'(c + d + a - b)", False), ("8'({c, 2'b0} - d + 8'(a) - 9)", False),
         ("{1'b0, 5'(c + d)} + 6'(a)", None), ("5'({e[0], e[4:1]} + d)", True), ("5'(e + {e[1:0], 3'b0} + d)", None), ("6'(e + 6'(a) + b)", None)]


def test():
    bad = 0
    with tempfile.TemporaryDirectory(dir=os.path.expanduser('~/chip')) as t:
        with open(f'{t}/t.sv', 'w') as f:
            for k, (e, _) in enumerate(TESTS):
                w = int(re.match(r'(\d+)', e)[1]) if e[0].isdigit() else 6
                f.write(f"module t{k}(input logic [2:0] a, b, input logic [4:0] c, d, output logic [{w-1}:0] y); wire [4:0] e = c + d; assign y = {e}; endmodule\n")
            f.write('module top(input logic [2:0] a, b, input logic [4:0] c, d); ' + ''.join(f't{k} u{k}(.a, .b, .c, .d, .y()); ' for k in range(len(TESTS))) + 'endmodule\n')
        yosys(['-m', 'slang'] if glob.glob(f'{TC}/../share/yosys/plugins/slang.so') else [], f"read_slang --keep-hierarchy --top top {t}/t.sv; hierarchy -top top; proc; opt_expr; opt_clean; opt -nodffe -nosdff; wreduce; peepopt; opt_clean; booth; write_json {t}/t0.json; alumacc; write_json {t}/t1.json")
        d = [json.load(open(f'{t}/t{q}.json'))['modules'] for q in (0, 1)]
        for k, (e, wrong) in enumerate(TESTS):
            r = []
            for mods, step in zip(d, ('alumacc', 'arith_tree')):
                one = {'modules': {n: m for n, m in mods.items() if re.fullmatch(rf't{k}(\$.*)?', n)}}; assert len(one['modules']) == 1, (k, list(mods))
                sys.stdout = open(os.devnull, 'w'); r.append(run(one, step)); sys.stdout = sys.__stdout__
            ok = r[0]['ok'] and not r[0]['WRONG'] and not r[0]['NOT DECIDED'] and (wrong is None or bool(r[1]['WRONG']) == wrong); bad += not ok
            print(f"{'ok   ' if ok else 'BAD  '} {e:62} alumacc: {dict(r[0])}  arith_tree: {dict(r[1])}")
    return bad


def expression(rnd, depth=0):
    """a random expression of the inputs a, b, c, d (3, 4, 6, 7 bits)"""
    v = lambda: rnd.choice(('a', 'b', 'c', 'd', "signed'(a)", "signed'(b)", "signed'(c)", "signed'(d)", f"{rnd.randint(2, 6)}'d{rnd.randint(0, 3)}", f"-{rnd.randint(3, 6)}'sd{rnd.randint(1, 3)}"))
    if depth >= 2 or depth and rnd.random() < .3:
        return v()
    x, y = expression(rnd, depth + 1), expression(rnd, depth + 1); o = rnd.choice(('+', '+', '-', '*', '*', '<', '>=', '=='))
    if o == '*':
        x, y = v(), v()        # (products of inputs only: larger ones are beyond the solver)
    if o in ('<', '>=', '=='):
        return f"({x} {o} {y})"
    return f"{'signed' if rnd.random() < .5 else 'unsigned'}'({x} {o} {y})" if rnd.random() < .4 else f"({x} {o} {y})"


def random_tests(n, seed):
    rnd = random.Random(seed); bad = und = 0; steps = ('booth', 'alumacc'); hit = collections.Counter()
    with tempfile.TemporaryDirectory(dir=os.path.expanduser('~/chip')) as t:
        big = lambda: rnd.choice(('b', 'c', 'd', "signed'(b)", "signed'(c)", "signed'(d)"))      # (booth takes products of 4 x 4 bits and more with 8 bits and more of result)
        ex = [(rnd.randint(8, 16), f"{big()} * {big()}{rnd.choice(('', '', ' + a', ' - ' + big()))}") if k % 3 == 0 else (rnd.randint(4, 16), expression(rnd)) for k in range(n)]
        open(f'{t}/t.sv', 'w').write(''.join(f"module t{k}(input logic [2:0] a, input logic [3:0] b, input logic [5:0] c, input logic [6:0] d, output logic [{w-1}:0] y); assign y = {e}; endmodule\n" for k, (w, e) in enumerate(ex)))
        for k, (w, e) in enumerate(ex):
            open(f'{t}/{k}.ys', 'w').write(f"read_slang --top t{k} {t}/t.sv\nhierarchy -top t{k}\nproc\nopt_expr\nopt_clean\nopt -nodffe -nosdff\nwreduce\npeepopt\nopt_clean\nrename t{k} s0\n" + ''.join(
                f"copy s{i} s{i+1}\nselect s{i+1}\n{p}\nselect -clear\n" for i, p in enumerate(steps)) + ''.join(
                f"miter -equiv -flatten s{i} s{i+1} m{i}\nlog PROOF {p}\nsat -timeout 100 -verify-no-timeout -prove trigger 0 m{i}\n" for i, p in enumerate(steps)) + "stat s0 s1 s2\n")
            r = subprocess.run([f'{TC}/yosys', '-s', f'{t}/{k}.ys'], capture_output=True, text=True); o = r.stdout + r.stderr
            res = dict(zip(steps, re.findall(r'SAT proof finished - (no model found: SUCCESS|model found: FAIL)|(timeout)', o)))
            if len(res) < len(steps) and 'imeout' not in o:
                sys.exit(f'chip_sums_check: {e}: {o[-800:]}')
            for p in steps:
                v = ''.join(res.get(p, ('', 'timeout'))); hit[(p, 'proven equal' if 'SUCCESS' in v else 'WRONG' if 'FAIL' in v else 'NOT DECIDED')] += 1
                if 'SUCCESS' not in v:
                    bad += 1; print(f'{p}: {v}: {w} bits = {e}')
            for i, p in enumerate(steps):
                a, b = (re.search(rf'=== s{q} ===(.*?)(?:===|\Z)', o, re.S)[1] for q in (i, i + 1)); hit[(p, 'changed something')] += re.findall(r'.*\$.*', a) != re.findall(r'.*\$.*', b)
    print(f'{n} random expressions, seed {seed}:'); [print(f'  {p:16} {w:18} {k}') for (p, w), k in sorted(hit.items())]
    return bad


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('design', nargs='?'); ap.add_argument('--step', default='alumacc'); ap.add_argument('--list', action='store_true'); ap.add_argument('--test', action='store_true'); ap.add_argument('--random', type=int); ap.add_argument('--seed', type=int, default=1)
    a = ap.parse_args()
    if a.test:
        sys.exit(test() != 0)
    if a.random:
        sys.exit(random_tests(a.random, a.seed) != 0)
    r = run(json.load(open(a.design)), a.step, a.list); sys.exit(bool(r['WRONG'] or r['NOT DECIDED']))


if __name__ == '__main__':
    main()
