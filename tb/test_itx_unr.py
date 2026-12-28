"""Fuzz the unrolled 1D inverse transform engine (rtl/itx_unr.sv) against the spec model.

Every program (DCT4 .. DCT64, ADST8, ADST16) as a pass of the 2D block uses it: prog and r set, two idle clocks, then a
new vector EVERY clock, or with gaps (elements 0 .. 31; those at or above the transform's size hold anything unless the size is 64,
whose elements above 31 are zero), each result read depth + 1 clocks after its vector. Amplitudes go up to the clamp
range, so that Hadamards clamp (the model's H is wrapped to count the vectors in which one did; a pass must have some).
Before the random vectors, one aimed vector for each Hadamard output and each end of the range, so that this output clamps there
(AV1-30: 1,440 random vectors a program clamp half of DCT64's and ADST16's outputs and no more). For 126 of DCT64's 640 none is found.
And one for each butterfly output and sign, as large as the bitstream may make it: the constant multipliers' upper bits.
Env: ITX_FUZZ_ITERS vectors a pass (default 60), ITX_FUZZ_PASSES passes a program (default 24), ITX_FUZZ_SEED.
"""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

import itx_model as m

TW = int(os.environ.get("ITX_TW", "20"))
MASK = (1 << TW) - 1
SUMS = []                                                 # (x + y, x - y) of every Hadamard, since last reset
OUTS = []                                                 # both outputs of every butterfly, likewise
CLAMPS = [0]                                              # Hadamard outputs the model clamped, since last reset
_H = m.H


def _counting_h(T, a, b, flip, r):
    x, y = T[a], T[b]
    if flip:
        x, y = y, x
    SUMS.extend((x + y, x - y))
    if not (m.fits(x + y, r) and m.fits(x - y, r)):
        CLAMPS[0] += 1
    _H(T, a, b, flip, r)


_B = m.B


def _noting_b(T, a, b, angle, flip, r):
    _B(T, a, b, angle, flip, r)
    OUTS.extend((T[a], T[b]))


m.H = _counting_h
m.B = _noting_b

PROGRAMS = [(0, 2, 0, 2), (1, 3, 0, 4), (2, 4, 0, 6), (3, 5, 0, 8), (4, 6, 0, 10), (5, 3, 1, 5), (6, 4, 1, 7)]   # (pid, n, cls, depth)


def transform(vec, n, cls, r):
    """(the model's result, every Hadamard's sum and difference before its clamp, every butterfly's outputs)"""
    SUMS.clear(); OUTS.clear()
    T = (vec + [0] * 32)[:1 << n]
    (m.inv_dct if cls == 0 else m.inv_adst)(T, n, r)
    return T, list(SUMS), list(OUTS)


def aimed(n, cls):
    """{r: vectors} that clamp each Hadamard output at each end: inputs in proportion to what the output takes of each (its
    response to that input alone), or only their signs, or only the large ones, as large as a clamp needs. The same for the
    butterflies' outputs, at 0.98 .. 0.6 of the range (more is not allowed). And how many of both were found"""
    N = min(1 << n, 32); sgn = lambda x: (x > 0) - (x < 0)
    resp = [transform([4096 if j == e else 0 for j in range(32)], n, cls, 30) for e in range(N)]
    out = {16: [], 18: []}

    def find(kind, i, up):                                # kind 1: a Hadamard, 2: a butterfly
        w = [resp[e][kind][i] * (1 if up else -1) for e in range(N)]; q = max(map(abs, w)) or 1
        for r in ((16, 18) if kind == 1 else (18,)):
            lim = 1 << (r - 1)
            for u in ([x / q for x in w], [sgn(x) for x in w], [x / q if abs(x) > q / 3 else 0 for x in w], [sgn(x) if abs(x) > q / 2 else 0 for x in w]):
                gain = sum(a * b for a, b in zip(u, w)) / 4096
                for over in ((1.01, 1.1, 1.3) if kind == 1 else (0.98, 0.9, 0.75, 0.6)):
                    if gain and lim * over / gain < lim:
                        vec = [round(lim * over / gain * a) for a in u] + [0] * (32 - N)
                        try:
                            T, *got = transform(vec, n, cls, r)
                        except m.Nonconformant:
                            continue
                        x = got[kind - 1][i] if up else -got[kind - 1][i]
                        if (x >= lim + (not up)) if kind == 1 else (x > lim / 2):
                            out[r].append((vec, T)); return 1
        return 0
    return out, [sum(find(kind, i, up) for i in range(len(resp[0][kind])) for up in (0, 1)) for kind in (1, 2)]


def pack(vec):
    v = 0
    for i, x in enumerate(vec):
        v |= (x & MASK) << (i * TW)
    return v


def unpack(v, count):
    out = []
    for i in range(count):
        x = (v >> (i * TW)) & MASK
        if x >> (TW - 1):
            x -= 1 << TW
        out.append(x)
    return out


@cocotb.test()
async def fuzz_vs_model(dut):
    iters = int(os.environ.get("ITX_FUZZ_ITERS", "60"))
    passes = int(os.environ.get("ITX_FUZZ_PASSES", "24"))
    rng = random.Random(int(os.environ.get("ITX_FUZZ_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.in_vec.value = 0
    dut.prog.value = 0
    dut.r.value = 16
    dut.vld.value = 0
    await ClockCycles(dut.clk, 3)

    checked = gapped = 0
    clamped = {p[0]: 0 for p in PROGRAMS}
    order = [p + (None,) for p in PROGRAMS for _ in range(passes)]
    rng.shuffle(order)
    ends = {}
    for p in PROGRAMS:
        got, ends[p[0]] = aimed(p[1], p[2])
        order = [p + ((r, vecs),) for r, vecs in got.items() if vecs] + order
    assert [e[0] for e in ends.values()] == [8, 32, 96, 256, 514, 32, 96], f"ends of a clamp reached by an aimed vector, per program: {ends}"
    for pid, n, cls, depth, given in order:
        N = 1 << n
        r, vecs = given or (rng.choice([16, 16, 18, 18]), [])          # the clamp ranges of 8 and 10 bits a sample
        while not given and len(vecs) < iters:
            amp = rng.choice([50, 500, 3000, 20000, 1 << (r - 3), 1 << (r - 2), (1 << (r - 1)) - 1])
            vec = [rng.randint(-amp, amp) for _ in range(32)]
            if rng.random() < 0.5:                        # sparse, like real coefficient rows
                vec = [x if rng.random() < rng.choice([0.06, 0.15]) else 0 for x in vec]
            CLAMPS[0] = 0
            try:
                T = (vec + [0] * 32)[:N]
                (m.inv_dct if cls == 0 else m.inv_adst)(T, n, r)
            except m.Nonconformant:
                continue
            if any(not m.fits(x, TW) for x in T):
                continue
            clamped[pid] += CLAMPS[0] > 0
            vecs.append((vec, T))
        await Timer(1, "ns")
        dut.prog.value = pid
        dut.r.value = r
        dut.in_vec.value = 0
        await ClockCycles(dut.clk, 2)                     # prog / r two clocks ahead of the first vector
        # back to back, or (every second pass) with gaps of anything between the vectors, which no register takes
        gaps = rng.random() < 0.5
        slots = []
        for k in range(len(vecs)):
            slots += [None] * (rng.choice([0, 0, 1, 1, 2, 5, 12]) if gaps else 0) + [k]
        slots += [None] * (depth + 1)
        got, live = [], 0                                 # live: bit i = a vector was given i clocks ago
        for t, k in enumerate(slots):
            await Timer(1, "ns")
            dut.in_vec.value = pack(vecs[k][0]) if k is not None else pack([rng.randint(-1 << 17, (1 << 17) - 1) for _ in range(32)])
            live = live << 1 | (k is not None)
            dut.vld.value = live & 0x7FF
            await RisingEdge(dut.clk)                     # vector k is taken by the input register here
            await ReadOnly()                              # the result of the vector of depth clocks ago is on out_vec after this edge
            if live >> depth & 1:
                got.append(unpack(int(dut.out_vec.value), 64))
        gapped += gaps
        for k, (vec, T) in enumerate(vecs):
            assert got[k][:N] == T and not any(got[k][N:]), (f"pid {pid} (n={n} cls={cls} r={r}) vector {k}\n in={vec}\n exp={T}\n got={got[k]}")
            checked += 1
    assert all(v > 0 for v in clamped.values()), f"a program without a clamping vector: {clamped}"
    dut._log.info(f"OK: {checked} vectors in {len(order)} passes ({gapped} with gaps between the vectors, the others back to back) across {len(PROGRAMS)} programs match the spec model; "
                  f"vectors with a Hadamard that clamped, per program: {clamped}; aimed at one end of one clamp, of one butterfly: {ends}")
