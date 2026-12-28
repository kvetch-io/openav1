#!/usr/bin/env python3
"""Generate rtl/itx_unr.sv: the unrolled 1D inverse transform engine (docs/itx-fast.md section 7, K60-165).

Where rtl/itx_lvl.sv (tools/gen_itx_lvl.py) folds every level of a transform through 32 pair units, one level a clock
for one packed vector, this engine gives every level its own hardware and a register after it, so it takes a vector
EVERY clock and a pass of the 2D block costs its vectors plus the depth once (rtl/itx2d.sv with ITX_UNROLL = 1).

Three networks, each recorded from the spec model (tb/itx_model.py) with gen_itx_lvl.record():
  DCT64   10 levels, 81 rotations, 160 Hadamards. DCT-N (N = 4 .. 32) is its sub-network on the lanes below N: the
          result of DCT-N is read from the register after level 2 log2(N) - 3. The ASAP schedule alone would not allow
          that tap: an operation of a larger size that reads a lane below N (its last Hadamards) can be ready before
          the smaller transform's last level, and would overwrite that lane in the register the tap reads. Such an
          operation is held back to level 2 log2(N) - 2 or later (the depth of every size is unchanged, checked here).
  ADST16  7 levels, 20 rotations, 24 Hadamards;   ADST8  5 levels, 8 rotations, 8 Hadamards.

  prog 0 DCT4   1 DCT8   2 DCT16   3 DCT32   4 DCT64   5 ADST8   6 ADST16      (the numbers of itx_lvl)
  depth (clocks from the input register to the output): 2 4 6 8 10 5 7           (the levels of itx_lvl)

Input: elements 0 .. 31 of the vector. Every vector the 2D block transforms is zero from element 32 on (coefficients
exist in the top-left 32x32 only, and the row pass leaves rows >= 32 zero), so the 32 lanes of the DCT64 network whose
input would be one of those elements are constants, and the 16 first-level rotations of the 64-point part have one
operand each.

A rotation by a constant angle, x = a c - b s, y = a s + b c, each then Round2 by 12 and registered, is written as one
sum of shifted copies of a and b an output, a copy for each non-zero digit of the constants in canonical signed digit
form (2 to 6 digits), so that a synthesis tool builds one carry-save tree and one carry chain an output (2026-12-22,
K60-135; until then products, a carry chain each: 5.1 .. 5.4 kNAND2-eq and 1.46 .. 1.59 ns a rotation of 22 bits in
Nangate45, against 2.9 .. 4.2 kNAND2-eq and 0.87 .. 1.01 ns):
  one operand zero        its copies only
  |c| = |s| (angle 32)    p = a - k b, q = k a + b, k = s / c = +-1; x = c p, y = c q: the copies of one operand
  otherwise               the copies of a and of b
A signed word v of w bits enters the sum as v + 2^(w-1), its sign bit inverted, which is never negative and needs no
sign extension; -v as its complement, -v - 1 + 2^(w-1). What that adds is known, and goes with the rounding into the
one constant of the sum (copies()).

The ADST networks have no hardware of their own (2026-12-22, K60-135; until then 28 rotations and 32 Hadamards). A
pass is of one program, so while it is an ADST the DCT network's operations are free, any level at any time, and each
operation of the ADSTs has one there with its constants (share()): the operation's operands get a multiplexer and its
result stands in that operation's register.
  * ADST8 is a rotation level of its own followed by levels 2 .. 5 of ADST16 on lanes 0 .. 7: one mapping serves both.
  * Angles 8, 16 and 40 do not occur in the DCT; 120, 112 and 88 do. With the operands exchanged such a rotation gives
    x' = -y and y' = -x, and with 2047 for 2048 in its rounding exactly the negated results. All of them go into a
    Hadamard as its second operand, where a + (-b) and a - (-b) are its two outputs exchanged.
  * A value that waits for a later level waits in registers of DCT lanes that only pass on at those levels.
  * The odd ADST outputs are negative. Most of them wait before the output and are negated on the way into the first
    register they wait in (a negation behind the output multiplexer was the 2D block's longest path: 2.801 ns against
    2.266). Two come from a rotation by 32 in the last level: ADST8's (ADST16's lane 7) is c (a - b), negated by
    exchanging a and b; ADST16's lane 14 is c (a + b), where -c q + 2047 = c ~q + c + 2047.

Widths: each register has the bits its values can need (ranges()), for inputs of 18 bits and clamp ranges of at most 18
bits, which is what the 2D block gives at BitDepth 10 (BitDepth + 8): 18 bits after a Hadamard, 19 after a rotation. TW
is the width of the ports and the most any register has: with TW < 19 a value that does not fit wraps to TW bits, as
itx_pair's do. So the engine equals itx_lvl bit for bit on any input of 18 bits, conformant or not, for every clamp
range r from 16 to 18 (the clamp looks at bits 15 and up only; the 2D block's ranges are 16 and 18).

Usage: tools/gen_itx_unr.py > rtl/itx_unr.sv     --check: the network as emitted (levels, taps, the three rotation
forms, zero lanes, folded negation), simulated in Python against the model on random vectors (after every change).
"""
import random
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import itx_model as m  # noqa: E402
import gen_itx_lvl as g  # noqa: E402

OP_B, OP_H = g.OP_B, g.OP_H
NIN = 32                                  # input elements (the rest are zero)
DEPTH = {0: 2, 1: 4, 2: 6, 3: 8, 4: 10, 5: 5, 6: 7}


# ---------------------------------------------------------------- scheduling
def schedule(n, cls):
    """levels of ops [(op, a, b, angle, flip)] of the 2^n-point transform; for the DCT with the tap floors"""
    last = {}
    levels = []
    for op in g.record(n, cls):
        _, a, b, _, _ = op
        lv = 1 + max(last.get(a, -1), last.get(b, -1))
        if cls == 0:
            for k in range(2, n):                       # an op across the boundary of DCT-2^k waits for its tap
                if (a < (1 << k)) != (b < (1 << k)):
                    lv = max(lv, 2 * k - 2)
        last[a] = last[b] = lv
        while len(levels) <= lv:
            levels.append([])
        levels[lv].append(op)
    if cls == 0:
        for k in range(2, n + 1):
            N = 1 << k
            inner = max(L for L, ops in enumerate(levels) for (_, a, b, _, _) in ops if a < N and b < N)
            assert inner == 2 * k - 3, f"DCT{N}: sub-network ends at level {inner}"
            for L, ops in enumerate(levels[:2 * k - 2]):
                assert not any((a < N) != (b < N) for (_, a, b, _, _) in ops), f"DCT{N}: a cross op at level {L}"
    return levels


class Net:
    """one network: name, lanes, levels, the input element of each lane per program, and its taps"""

    def __init__(self, name, n, cls):
        self.name, self.n, self.cls, self.N = name, n, cls, 1 << n
        self.levels = schedule(n, cls)
        assert len(self.levels) == (2 * n - 2 if cls == 0 else DEPTH[5 if n == 3 else 6])
        self.last = {}                                   # lane -> last level that writes it
        for L, ops in enumerate(self.levels):
            for (_, a, b, _, _) in ops:
                self.last[a] = self.last[b] = L


NETS = [Net("dn", 6, 0), Net("s8", 3, 1), Net("s16", 4, 1)]      # DCT64 (+ sub-networks), ADST8, ADST16
PROG_NET = {0: (0, 2), 1: (0, 3), 2: (0, 4), 3: (0, 5), 4: (0, 6), 5: (1, 3), 6: (2, 4)}   # prog -> (net, n)


def dct_src(k):
    """lane k of the DCT network: {prog: input element or None (zero)} for the programs that use the lane"""
    return {p: (m.brev(p + 2, k) if m.brev(p + 2, k) < NIN else None) for p in range(5) if k < (1 << (p + 2))}


def dct_const0(k):
    """the lane has no input element in any program (a lane of the 64-point part whose element is 32 or above)"""
    return all(e is None for e in dct_src(k).values())


def dct_elems(k):
    """the distinct sources of lane k, the default first (the smallest program that uses the lane; a program that
    does not use the lane reads the default: whatever it holds does not reach that program's output)"""
    src = dct_src(k)
    return sorted(set(src.values()), key=lambda e: min(p for p in src if src[p] == e))


def dct_elem(k, prog):
    src = dct_src(k)
    return src[prog] if prog in src else dct_elems(k)[0]


def rot_form(c, s, za, zb):
    if za or zb:
        return "one"
    return "eq" if abs(c) == abs(s) else "two"


def csd(v):
    """canonical signed digits of v: [(shift, +1 or -1)]"""
    out, i, x = [], 0, v
    while x:
        if x & 1:
            d = 2 - (x & 3)                              # +1 or -1: the one that leaves two zeros behind
            out.append((i, d))
            x -= d
        x >>= 1
        i += 1
    assert sum(d << i for i, d in out) == v
    return out


def n_copies(c, s, za, zb):
    """shifted copies summed for the two outputs"""
    nc, ns = len(csd(c)), len(csd(s))
    return {"one": nc + ns, "eq": 2 * nc, "two": 2 * (nc + ns)}[rot_form(c, s, za, zb)]


WIN = 18                                                 # bits of an input element, and the widest clamp range


def ranges(net):
    """bits each lane's register needs after each level: [{lane: bits}], for inputs of WIN bits and clamps to WIN or fewer.
    A sum of two rotation outputs is clamped, so only chains of rotations grow."""
    full = (-(1 << (WIN - 1)), (1 << (WIN - 1)) - 1)
    rng = {k: (0, 0) if net.cls == 0 and dct_const0(k) else full for k in range(net.N)}
    def prod(k, c):
        v = (rng[k][0] * c, rng[k][1] * c)
        return min(v), max(v)

    def bits(r):
        return max(max(r[1], 0).bit_length(), max(-r[0] - 1, 0).bit_length()) + 1
    out = []
    for L, ops in enumerate(net.levels):
        new = dict(rng)
        for (op, a, b, ang, fl) in ops:
            la, lb = (b, a) if fl else (a, b)
            if op == OP_B:
                c, s = m.cos128(ang), m.sin128(ang)
                for lane, (ca, cb) in ((la, (c, -s)), (lb, (s, c))):
                    pa, pb = prod(a, ca), prod(b, cb)
                    lo, hi = pa[0] + pb[0], pa[1] + pb[1]
                    new[lane] = ((lo + 2048) >> 12, (hi + 2048) >> 12)
            else:
                new[la] = new[lb] = full
        rng = new
        out.append({k: bits(rng[k]) for k in range(net.N)})
    return out


class Share:
    """where the ADSTs run on the DCT network: use[(L, a, b)] = the operands an operation takes in an ADST pass, for its
    lanes a and b, each a list [(programs, value)]; hold[(L, k)] = the value a lane that passes on at level L takes
    instead, and whether negated; mirror = the operations that round with 2047 then; negx, negy = the rotations by 32 whose
    x (operands exchanged) or y is negated then; sign = the registers with one more bit then, dt<level>_<lane> above them
    (the negative of the least value); val[(l, lane)] = (level, lane, negated) of the register
    that holds lane `lane` of ADST16 after its level l; elem[e] = the lane of the input registers with element e"""


def share():
    dn, s8, s16 = NETS
    w = ranges(dn)
    sh = Share()
    sh.use, sh.hold, sh.mirror, sh.val, sh.elem, sh.negx, sh.negy, sh.sign = {}, {}, set(), {}, {}, set(), set(), set()
    odd = {lane for lane, neg in g.out_perm(4, 1) if neg}
    assert {lane for lane, neg in g.out_perm(3, 1) if neg} == {k for k in odd if k < 8}
    negated = set()                                      # odd lanes whose rotation already negates them
    # input elements: a lane that has element e for some DCT keeps it for the ADSTs (a matching, by augmenting paths)
    lane_of = {}

    def place(e, seen):
        for k in range(64):
            if k not in seen and e in dct_src(k).values():
                seen.add(k)
                if k not in lane_of or place(lane_of[k], seen):
                    lane_of[k] = e
                    return True
        return False
    for e in range(16):
        assert place(e, set()), e
    sh.elem = {e: k for k, e in lane_of.items()}
    # ADST8 behind its first level is ADST16's levels 2 .. 5 on lanes 0 .. 7
    for l in range(1, 5):
        assert sorted(s8.levels[l]) == sorted(o for o in s16.levels[l + 1] if o[1] < 8 and o[2] < 8)

    def unit(op, ang):
        """a free operation of the DCT, the shallowest: rotation by `ang` with two operands, or a Hadamard"""
        for L, ops in enumerate(dn.levels):
            for (o, a, b, g_, fl) in ops:
                if o == op and (L, a, b) not in sh.use and (op != OP_B or (g_ == ang and not (L == 0 and (dct_const0(a) or dct_const0(b))))):
                    return L, a, b, fl
        return None

    def rotation(ang, va, vb, progs, nx=False, ny=False):
        """the registers with (x, y) of the rotation of the values va, vb: ((L, k, negated), (L, k, negated))"""
        u = unit(OP_B, ang)
        neg = u is None
        if neg:
            u = unit(OP_B, 128 - ang)
            va, vb = vb, va
        L, a, b, fl = u
        if nx or ny:
            assert ang == 32 and not neg and not (nx and ny)
            (sh.negx if nx else sh.negy).add((L, a, b))
            if nx:
                va, vb = vb, va
        assert w[L][a] == w[L][b] == WIN + 1
        sh.use[(L, a, b)] = ([(progs, va)], [(progs, vb)])
        if neg:
            sh.mirror.add((L, a, b))
        x, y = ((L, b, neg), (L, a, neg)) if fl else ((L, a, neg), (L, b, neg))
        return (y, x) if neg else (x, y)
    ip8, ip16 = g.in_perm(3, 1), g.in_perm(4, 1)
    v8 = {}
    for (op, a, b, ang, fl) in s8.levels[0]:
        x, y = rotation(ang, ("in", sh.elem[ip8[a]]), ("in", sh.elem[ip8[b]]), (5,))
        v8[b if fl else a], v8[a if fl else b] = x, y
    val = {k: ("in", sh.elem[ip16[k]]) for k in range(16)}
    born = {}                                            # lane -> the level that gave it its present value
    waits = []                                           # (lane, first level, levels) a value stands still
    for l, ops in enumerate(s16.levels):
        new = dict(val)
        for (op, a, b, ang, fl) in ops:
            for k in (a, b):
                assert l == 0 or born[k] == l - 1
            la, lb = (b, a) if fl else (a, b)
            if op == OP_B:
                # an odd output that comes from this rotation and is an output of ADST8 or ADST16 at once
                now = {k for k in (la, lb) if k in odd and ((k < 8 and l == 5) or l == 6)}
                negated |= now
                new[la], new[lb] = rotation(ang, val[a], val[b], (6,) if l < 2 or a >= 8 else (5, 6), la in now, lb in now)
            else:
                assert not val[la][2]
                L, p, q, f = unit(OP_H, 0)
                p, q = (q, p) if f else (p, q)
                src = []
                for k in (la, lb):
                    if l == 2 and k < 8:
                        assert not val[k][2]
                        src.append([((5,), v8[k]), ((6,), val[k])])
                    else:
                        src.append([((5, 6), val[k])])
                sh.use[(L, q, p) if f else (L, p, q)] = (src[1], src[0]) if f else (src[0], src[1])
                new[la], new[lb] = ((L, q, False), (L, p, False)) if val[lb][2] else ((L, p, False), (L, q, False))
            for k in (a, b):
                if l + 1 < len(s16.levels) and not any(k in o[1:3] for o in s16.levels[l + 1]):
                    waits.append((k, l + 1))
                born[k] = l
        val = new
        for k in range(16):
            sh.val[(l, k)] = val[k]
    sh.v8 = v8
    # the values that stand still to the end: a run of DCT lanes that pass on
    end = len(s16.levels)
    for k, l0 in sorted(waits, key=lambda x: x[1]):
        assert not any(k in o[1:3] for l in range(l0, end) for o in s16.levels[l]), "a value that waits and is used again"
        src = sh.val[(l0 - 1, k)]
        assert not src[2]
        neg = k in odd and k not in negated
        negated |= {k} if neg else set()
        n, need = end - l0, WIN + 1 if neg else w[src[0]][src[1]]

        def passes(L, j):
            return (0 < L < len(dn.levels) and w[L][j] >= min(need, WIN) and (L, j) not in sh.hold and (L, j) not in taken
                    and not any(j in o[1:3] for o in dn.levels[L]))
        taken = {(r[0], r[1]) for r in getattr(sh, "runs", [])}
        L, j = next((L, j) for j in range(64) for L in range(1, len(dn.levels) - n + 1) if all(passes(L + i, j) for i in range(n)))
        sh.hold[(L, j)] = src, neg
        sh.runs = getattr(sh, "runs", []) + [(L + i, j) for i in range(n)]
        for i in range(n):
            sh.val[(l0 + i, k)] = (L + i, j, False)
            if w[L + i][j] < need:
                sh.sign.add((L + i, j))
    assert negated == odd
    return sh


# ---------------------------------------------------------------- python simulation of what is emitted
def wrap(x, tw):
    x &= (1 << tw) - 1
    return x - (1 << tw) if x >> (tw - 1) else x


def rot(a, b, c, s, za, zb, tw):
    """the two registered outputs (x, y) of a rotation as the RTL computes them"""
    f = rot_form(c, s, za, zb)
    if f == "one":
        x, y = (-b * s, b * c) if za else (a * c, a * s)
    elif f == "eq":
        k = s // c
        x, y = c * (a - k * b), c * (k * a + b)
    else:
        x, y = a * c - b * s, a * s + b * c
    assert (x, y) == (a * c - b * s, a * s + b * c)
    return wrap((x + 2048) >> 12, tw), wrap((y + 2048) >> 12, tw)


def sim(prog, vec, r, tw=20):
    """out_vec (64 lanes) of program prog for the input elements vec (NIN of them)"""
    ni, n = PROG_NET[prog]
    net = NETS[ni]
    N = 1 << n
    if net.cls == 0:
        T = [0 if dct_elem(k, prog) is None else vec[dct_elem(k, prog)] for k in range(64)]
        zero = [dct_const0(k) for k in range(64)]                     # lanes that do not exist
        depth = 2 * n - 2
    else:
        ip = g.in_perm(n, 1)
        T = [vec[ip[i]] for i in range(N)]
        zero = [False] * N
        depth = len(net.levels)
    op_ = g.out_perm(n, net.cls)
    lo, hi = -(1 << (r - 1)), (1 << (r - 1)) - 1
    width = ranges(net)
    for L in range(depth):
        new = list(T)
        for (op, a, b, ang, fl) in net.levels[L]:
            if op == OP_B:
                za, zb = (L == 0 and zero[a]), (L == 0 and zero[b])
                assert not (za and zb)
                la, lb = (b, a) if fl else (a, b)                     # the lanes that take x and y
                x, y = rot(T[a], T[b], m.cos128(ang), m.sin128(ang), za, zb, tw)
                new[la], new[lb] = x, y
            else:
                assert L > 0
                aa, bb = (b, a) if fl else (a, b)
                sx, sy = T[aa], T[bb]
                new[aa] = m.clip3(lo, hi, sx + sy)
                new[bb] = m.clip3(lo, hi, sx - sy)
        T = new
        assert all(m.fits(T[k], width[L][k]) for k in range(N)), f"prog {prog} level {L}: a value outside its register"
    out = [0] * 64
    for i in range(N):
        out[i] = wrap(-T[op_[i][0]], tw) if op_[i][1] else T[op_[i][0]]
    return out


def check(iters=400, seed=1, tw=20):
    rng = random.Random(seed)
    check_sums()
    for prog in range(7):
        ni, n = PROG_NET[prog]
        cls = NETS[ni].cls
        N = 1 << n
        good = 0
        while good < iters:
            r = rng.choice([16, 16, 18])
            amp = rng.choice([50, 500, 3000, 20000])
            vec = [rng.randint(-amp, amp) for _ in range(NIN)]        # elements >= N: whatever (must not matter)
            if rng.random() < 0.3:
                vec = [x if rng.random() < 0.15 else 0 for x in vec]
            row = (vec + [0] * 64)[:N]
            try:
                T = list(row)
                (m.inv_dct if cls == 0 else m.inv_adst)(T, n, r)
            except m.Nonconformant:
                continue
            got = sim(prog, vec, r, tw)
            assert got[:N] == T and not any(got[N:]), f"prog {prog} mismatch\n vec={vec}\n exp={T}\n got={got}"
            good += 1
        print(f"prog {prog} ({'DCT' if cls == 0 else 'ADST'}{N}): depth {DEPTH[prog]}, {iters} random vectors match the model",
              file=sys.stderr)
    dn = NETS[0]
    n = sum(n_copies(m.cos128(ang), m.sin128(ang), L == 0 and dct_const0(a), L == 0 and dct_const0(b))
            for L, ops in enumerate(dn.levels) for (op, a, b, ang, fl) in ops if op == OP_B)
    sh = share()
    print(f"DCT64: {n} shifted copies summed; of its operations {len(sh.use)} serve the ADSTs too, of its registers "
          f"{len(sh.hold)} hold a waiting value", file=sys.stderr)


# ---------------------------------------------------------------- SystemVerilog emission
def copies(c):
    """the shifted copies of a word v of w bits in the sum of c v, and what they leave for the sum's constant:
    ([(shift, sign)], units, shifts): c v = the copies + units - shifts 2^(w-1)"""
    d = csd(c)
    return d, sum(1 << i for i, s in d if s < 0), sum(1 << i for i, s in d)


def total(name, wo, parts, mirror=False, more=0):
    """the declaration and the assignment of the sum (parts: (word, width, constant) each) + 2048, of 12 + wo bits; mirror:
    + 2047 + more in an ADST pass (share())"""
    terms, const, sub = [], 2047 if mirror else 2048, ""
    for v, w, c in parts:
        d, units, shifts = copies(c)
        for i, s in d:
            body = f"~{v}[{w}-1], {v}[{w}-2:0]" if s > 0 else f"{v}[{w}-1], ~{v}[{w}-2:0]"
            terms.append(f"(12+{wo})'({{{body}" + (f", {i}'d0" if i else "") + "})")
        const += units
        sub += f" - ((12+{wo})'({shifts}) << ({w}-1))"
    if mirror:
        terms.append(f"(adst ? (12+{wo})'({more}) : (12+{wo})'(1))" if more else f"(12+{wo})'(!adst)")
    return [f"    logic [12+{wo}-1:0] {name};", f"    assign {name} = {' + '.join(terms)}", f"        + ((12+{wo})'({const}){sub});"]


def check_sums():
    """the copies and the constant as emitted, every bit of the sum (a unit bench sees bits 12 and up only: a constant one
    off shows there once in 4096 vectors), for every constant of the networks and both signs"""
    n = 0
    for net in NETS:
        for ops in net.levels:
            for (op, _, _, ang, _) in ops:
                for c in ({m.cos128(ang), m.sin128(ang)} if op == OP_B else ()):
                    for c_, w in ((c, 18), (-c, 18), (c, 19), (-c, 19), (c, 20), (-c, 20)):
                        d, units, shifts = copies(c_)
                        for v in (0, -1, 1, (1 << (w - 1)) - 1, -(1 << (w - 1)), 0x1A5A5):
                            u = (v & ((1 << w) - 1)) ^ (1 << (w - 1))                    # sign bit inverted
                            got = sum((u if s > 0 else u ^ ((1 << w) - 1)) << i for i, s in d) + units - (shifts << (w - 1))
                            assert got == c_ * v, (c_, w, v, got)
                            n += 1
    print(f"constant products: {n} sums of shifted copies exact", file=sys.stderr)


CLASSES = (8, 16, 32, 64)                                # DCT lanes by the smallest size (from 8) that has them


def clocked(w, en, lines, regs):
    """one always_ff under an enable; in simulation with HELD_JUNK random bits in the registers that are not enabled, so
    that a use without the enable is seen"""
    w(f"    always_ff @(posedge clk) if ({en}) begin")
    for x in lines:
        w(x)
    w("    end")
    w("`ifdef HELD_JUNK")
    w("    else begin   /* verilator lint_off WIDTH */")
    for i in range(0, len(regs), 12):
        w(f"        {{{', '.join(regs[i:i + 12])}}} <= {{8{{$urandom}}}};")
    w("    end   /* verilator lint_on WIDTH */")
    w("`endif")


def emit():
    o = []
    w = o.append
    w("// Generated by tools/gen_itx_unr.py — do not edit. Unrolled 1D inverse transform engine: every spec level its own")
    w("// hardware with a register after it, one vector a clock (rtl/itx2d.sv with ITX_UNROLL = 1; docs/itx-fast.md).")
    w("// Programs (as itx_lvl): 0 DCT4, 1 DCT8, 2 DCT16, 3 DCT32, 4 DCT64, 5 ADST8, 6 ADST16.")
    w("// out_vec holds the transform of the in_vec of depth + 1 clocks before: one clock for the input register, then")
    w("// depth = 2, 4, 6, 8, 10, 5, 7 levels. in_vec: elements 0 .. 31 (every vector of the 2D block is zero above).")
    w("// prog and r pass through a register: they must be stable from two clocks before the first in_vec of a pass")
    w("// until its last out_vec has been taken. No reset and no valid: the wrapper carries a valid bit beside the data and gives")
    w("// it here: vld[0]: in_vec is a vector of the pass, vld[i]: it was one i clocks ago. A register is clocked only when the")
    w("// pass's program uses it and a vector reaches it (K60-283): in a DCT the registers of its lanes and levels, in an ADST")
    w("// those lent to it, each at the ADST's own time. What a register holds without its enable is not used: HELD_JUNK")
    w("// (simulation) puts random bits there.")
    w(f"// An element of in_vec has at most {WIN} significant bits and r is at most {WIN} (BitDepth 10).")
    w("module itx_unr #(")
    w("    parameter int TW = 20")
    w(") (")
    w("    input  logic             clk,")
    w("    input  logic [2:0]       prog,")
    w("    input  logic [4:0]       r,          // Hadamard clamp range (bits)")
    w(f"    input  logic [{len(NETS[0].levels)}:0]      vld,        // clocks since a vector of the pass was given: bit i = i")
    w(f"    input  logic [{NIN}*TW-1:0] in_vec,")
    w("    output logic [64*TW-1:0] out_vec")
    w(");")
    dn = NETS[0]
    wd = ranges(dn)
    sh = share()
    used = sorted({b for lv in wd for b in lv.values() if b > 1} | {WIN})
    wmax = used[-1]
    w("    // register widths: the bits the values can need, and never more than TW")
    for b in used:
        w(f"    localparam int W{b} = (TW < {b}) ? TW : {b};")
    w(f"    localparam int HW = W{wmax};      // a Hadamard's widest operand")
    w("    logic [2:0] prog_q;")
    w("    logic       adst, adst8;    // the pass is an ADST; it is the ADST8")
    w(f"    logic signed [W{WIN}-1:0] clip_lo, clip_hi;")
    w("    logic [HW-1:15]       ovm;        // bit j: j >= r - 1")
    w("    logic       adst16;         // it is the ADST16")
    w("    logic [3:0] dct_c;          // the pass is a DCT with the lanes below 8, 8 .. 15, 16 .. 31, 32 .. 63")
    w(f"    logic [{len(dn.levels) - 1}:0] dct_l;          // the pass is a DCT with level L")
    w("    always_ff @(posedge clk) begin")
    w("        prog_q  <= prog;")
    w("        adst16  <= (prog == 3'd6);")
    w("        dct_c   <= {prog == 3'd4, prog == 3'd3 || prog == 3'd4, prog >= 3'd2 && prog <= 3'd4, prog <= 3'd4};")
    w(f"        for (int l = 0; l < {len(dn.levels)}; l++) dct_l[l] <= (prog <= 3'd4) && (l < 2 * int'(prog) + 2);")
    w("        adst    <= (prog >= 3'd5);")
    w("        adst8   <= (prog == 3'd5);")
    w(f"        clip_lo <= -(W{WIN}'(1) <<< (r - 5'd1));")
    w(f"        clip_hi <=  (W{WIN}'(1) <<< (r - 5'd1)) - W{WIN}'(1);")
    w("        for (int j = 15; j < HW; j++) ovm[j] <= (j + 1 >= 32'(r));")
    w("    end")
    w("    // The Hadamard's clamp to r bits. A sum or difference (HW + 1 bits) fits r bits when its bits HW .. r - 1 are all")
    w("    // equal: above the range if it is positive with one of them set, below if negative with one of them clear. r is 16")
    w("    // or more (BitDepth + 8 for rows, max(BitDepth + 6, 16) for columns; itx2d's simulation guard), so only bits 15")
    w("    // and up are looked at: two small reductions an output instead of two comparisons against the bounds (itx_pair's")
    w("    // form; the same values for every r from 16 to 18).")
    w(f"    function automatic logic signed [W{WIN}-1:0] clp(input logic signed [HW:0] v);")
    w("        logic pos, neg;")
    w("        pos = !v[HW] && ((v[HW-1:15] & ovm) != '0);")
    w("        neg =  v[HW] && ((~v[HW-1:15] & ovm) != '0);")
    w(f"        return pos ? clip_hi : neg ? clip_lo : v[W{WIN}-1:0];")
    w("    endfunction")
    w(f"    logic signed [W{WIN}-1:0] in_e [{NIN}];")
    w(f"    always_comb for (int i = 0; i < {NIN}; i++) in_e[i] = in_vec[i*TW +: W{WIN}];")
    w("")
    # ---- input registers
    zero = [dct_const0(k) for k in range(64)]
    w("    // input register. DCT lanes: the bit-reversed element of the program's size, zero where that element is 32 or")
    w("    // above (a lane with no element in any program does not exist). For the ADSTs elements 0 .. 15 stand in the lanes")
    w("    // " + ", ".join(str(sh.elem[e]) for e in range(16)) + ".")
    w(f"    logic signed [W{WIN}-1:0] " + ", ".join(f"dx{k}" for k in range(64) if not zero[k]) + ";")
    dx = {}

    def ev(e):
        return "'0" if e is None else f"in_e[{e}]"
    for k in range(64):
        if zero[k]:
            continue
        src = dct_src(k)
        elems = dct_elems(k)
        src.update({p: e for e in range(16) if sh.elem[e] == k for p in (5, 6)})
        g_ = dx.setdefault((next(i for i, n in enumerate(CLASSES) if k < n), k in sh.elem.values()), ([], []))
        g_[1].append(f"dx{k}")
        if len(elems) == 1:
            g_[0].append(f"        dx{k} <= {ev(elems[0])};")
        else:
            g_[0].append("        case (prog_q)")
            for e in elems[1:]:
                ps = [p for p in src if src[p] == e]
                g_[0].append(f"            {', '.join(f'3{chr(39)}d{p}' for p in ps)}: dx{k} <= {ev(e)};")
            g_[0].append(f"            default: dx{k} <= {ev(elems[0])};")
            g_[0].append("        endcase")
    for (c, a), (lines, regs) in sorted(dx.items()):
        clocked(w, f"vld[0] && (dct_c[{c}]{' || adst' if a else ''})", lines, regs)
    w("")
    # ---- the network
    N, nl = 64, len(dn.levels)

    def reg(v):
        if v[0] != "in" and v[2:] and v[:2] in sh.sign:  # (as an ADST value; the DCT has no use for the bit)
            return f"$signed({{dt{v[0]}_{v[1]}, dn{v[0]}_{v[1]}}})", wd[v[0]][v[1]] + 1
        return (f"dx{v[1]}", WIN) if v[0] == "in" else (f"dn{v[0]}_{v[1]}", wd[v[0]][v[1]])

    def src(L, k):
        """the register lane k has before level L (None: zero)"""
        if L == 0:
            return None if zero[k] else ("in", k)
        return (L - 1, k) if wd[L - 1][k] > 1 else None
    w(f"    // ---------------------------------------------------------------- DCT64, its sub-networks and the ADSTs: {nl} levels")
    w("    // the register after each level, by width: dn<level>_<lane> (a lane that is zero until a later level has none before it)")
    for L in range(nl):
        for b in used:
            ks = [k for k in range(N) if wd[L][k] == b]
            if ks:
                w(f"    logic signed [W{b}-1:0] " + ", ".join(f"dn{L}_{k}" for k in ks) + ";")
    w("    logic " + ", ".join(f"dt{L}_{k}" for L, k in sorted(sh.sign)) + ";")
    # when an ADST writes a register lent to it: ADST16 at its level t; ADST8 (levels 1 .. 4 are ADST16's 2 .. 5) at t - 1
    t16, t8 = {}, {v[:2]: 0 for v in sh.v8.values()}
    for (l, k), v in sorted(sh.val.items()):
        assert t16.setdefault(v[:2], l) == l, "one register, two times"
        if k < 8 and 2 <= l <= 5:
            t8[v[:2]] = l - 1

    def group(L, k):
        return L, next(i for i, n in enumerate(CLASSES) if k < n), t16.get((L, k)), t8.get((L, k))
    decl, grp = [], {}

    def ff(L, k, line, *regs):
        g_ = grp.setdefault(group(L, k), ([], []))
        g_[0].append("        " + line)
        g_[1].extend(regs)
    for L, ops in enumerate(dn.levels):
        touched = set()
        for (op, a, b, ang, fl) in ops:
            touched |= {a, b}
            opd = []                                     # (name, width) of the two operands, None for a zero
            for i, k in enumerate((a, b)):
                r = src(L, k)
                if (L, a, b) in sh.use:
                    alts = sh.use[(L, a, b)][i]
                    rs = [reg(r)] + [reg(v) for _, v in alts]
                    bw = max(x[1] for x in rs)
                    nm = f"m{L}_{k}"
                    e = f"W{bw}'({reg(alts[-1][1])[0]})"
                    if len(alts) == 2:
                        assert alts[0][0] == (5,)
                        e = f"adst8 ? W{bw}'({reg(alts[0][1])[0]}) : {e}"
                    decl.append(f"    logic signed [W{bw}-1:0] {nm};")
                    decl.append(f"    assign {nm} = !adst ? W{bw}'({rs[0][0]}) : {e};")
                    opd.append((nm, bw))
                else:
                    opd.append(None if r is None else reg(r))
            if op == OP_B:
                c, s = m.cos128(ang), m.sin128(ang)
                la, lb = (b, a) if fl else (a, b)
                f = rot_form(c, s, opd[0] is None, opd[1] is None)
                mir = (L, a, b) in sh.mirror
                assert not (opd[0] is None and opd[1] is None) and not (mir and f != "two")
                t = f"r{L}_{a}_{b}"
                ox, oy = f"W{wd[L][la]}", f"W{wd[L][lb]}"
                pa, pb = [(o[0], f"W{o[1]}") if o else None for o in opd]
                if f == "one":
                    decl += total(t + "_x", ox, [(*pb, -s) if pa is None else (*pa, c)])
                    decl += total(t + "_y", oy, [(*pb, c) if pa is None else (*pa, s)])
                elif f == "eq":
                    k = s // c
                    decl.append(f"    logic signed [HW:0] {t}_p, {t}_q;")
                    decl.append(f"    assign {t}_p = (HW+1)'({pa[0]}) {'-' if k > 0 else '+'} (HW+1)'({pb[0]});")
                    q = f"(HW+1)'({pb[0]}) {'+' if k > 0 else '-'} (HW+1)'({pa[0]})"
                    ny = (L, a, b) in sh.negy
                    decl.append(f"    assign {t}_q = " + (f"({q}) ^ {{(HW+1){{adst}}}};" if ny else f"{q};"))
                    decl += total(t + "_x", ox, [(t + "_p", "(HW+1)", c)], (L, a, b) in sh.negx)
                    decl += total(t + "_y", oy, [(t + "_q", "(HW+1)", c)], ny, c if ny else 0)
                else:
                    decl += total(t + "_x", ox, [(*pa, c), (*pb, -s)], mir)
                    decl += total(t + "_y", oy, [(*pa, s), (*pb, c)], mir)
                ff(L, la, f"dn{L}_{la} <= {t}_x[12 +: {ox}];", f"dn{L}_{la}")
                ff(L, lb, f"dn{L}_{lb} <= {t}_y[12 +: {oy}];", f"dn{L}_{lb}")
            else:
                aa, bb = (b, a) if fl else (a, b)
                sx, sy = [o[0] for o in (opd[::-1] if fl else opd)]
                ff(L, aa, f"dn{L}_{aa} <= clp((HW+1)'({sx}) + (HW+1)'({sy}));", f"dn{L}_{aa}")
                ff(L, bb, f"dn{L}_{bb} <= clp((HW+1)'({sx}) - (HW+1)'({sy}));", f"dn{L}_{bb}")
        for k in range(N):
            if k in touched or wd[L][k] == 1:            # (1 bit: still zero)
                continue
            assert L > 0
            prev = f"dn{L - 1}_{k}"
            if (L, k) in sh.hold:
                v, neg = sh.hold[(L, k)]
                r, wk = reg(v)[0], f"W{wd[L][k]}"
                prev = f"adst ? {'-' if neg else ''}{wk}'({r}) : {wk}'({prev})"
            if (L, k) in sh.sign and (L, k) in sh.hold:
                ff(L, k, f"{{dt{L}_{k}, dn{L}_{k}}} <= adst ? {'-' if neg else ''}{wd[L][k] + 1}'({r}) : {wd[L][k] + 1}'(dn{L - 1}_{k});", f"dt{L}_{k}", f"dn{L}_{k}")
                continue
            if (L, k) in sh.sign:
                ff(L, k, f"dt{L}_{k} <= dt{L - 1}_{k};", f"dt{L}_{k}")
            ff(L, k, f"dn{L}_{k} <= {prev};", f"dn{L}_{k}")
    o.extend(decl)
    last = None
    for (L, c, a, b), (lines, regs) in sorted(grp.items(), key=lambda x: [-1 if v is None else v for v in x[0]]):
        if L != last:
            w(f"    // level {L}")
        last = L
        en = f"(vld[{L + 1}] && dct_l[{L}] && dct_c[{c}])"
        en += f" || (vld[{a + 1}] && adst16)" if a is not None else ""
        en += f" || (vld[{b + 1}] && adst8)" if b is not None else ""
        clocked(w, en, lines, regs)
    w("")
    # ---- taps
    w("    // output: the register after the program's last level (lanes above the transform's size read zero)")
    w("    always_comb begin")
    w("        out_vec = '0;")
    w("        case (prog_q)")
    for prog in range(7):
        ni, n = PROG_NET[prog]
        net = NETS[ni]
        N = 1 << n
        op_ = g.out_perm(n, net.cls)
        L = DEPTH[prog] - 1 if net.cls == 0 else 5 if n == 3 else 6
        w(f"            3'd{prog}: begin")
        for i in range(N):
            lane, neg = op_[i]
            if net.cls == 0:
                w(f"                out_vec[{i}*TW +: TW] = TW'(dn{L}_{lane});")
                continue
            v = sh.val[(L, lane)]
            assert not v[2] and neg == i % 2
            w(f"                out_vec[{i}*TW +: TW] = TW'({reg(v)[0]});")
        w("            end")
    w("            default: ;")
    w("        endcase")
    w("    end")
    w("`ifndef SYNTHESIS")
    w("    always_ff @(posedge clk) if (vld[0])")
    w(f"        for (int i = 0; i < {NIN}; i++)")
    w(f"            if (TW'(in_e[i]) != $signed(in_vec[i*TW +: TW])) $fatal(1, \"itx_unr: element %0d of in_vec does not fit {WIN} bits\", i);")
    w("`endif")
    w("endmodule")
    return "\n".join(o) + "\n"


def main():
    if "--check" in sys.argv:
        check()
        return
    sys.stdout.write(emit())


if __name__ == "__main__":
    main()
