"""Fuzz rtl/warp_setup.sv against tb/recon_model.py's warp_estimation (7.11.3.8) and setup_shear (7.11.3.6):
local mode from random warp-sample lists (the DUT receives the least-squares sums the syntax stage accumulates) or from
sums drawn directly (any size up to 2^23, singular and negative determinants, 16-bit vectors and centres), global mode from
random parameters: near the identity, over the whole range of the header, at the limits of the shear's validity (4|alpha| + 7|beta|
and 4|gamma| + 4|delta| at 65536 and the step below), and of all 24 bits. The inputs of the other mode carry noise. busy is looked at in every
clock, done must last one, and some runs are cut off by a reset. Env: WS_ITERS (default 300), WS_SEED."""
import os
import random
import types
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

import recon_model as rm
import av1_tables as T

LS_MV_MAX = rm.LS_MV_MAX


def ls_sums(cands, mi_size, mi_row, mi_col, mv):
    """The seven least-squares sums of warp_estimation over the (valid) samples, as blk_syntax accumulates them."""
    w4 = T.Num_4x4_Blocks_Wide[mi_size]
    h4 = T.Num_4x4_Blocks_High[mi_size]
    midY = mi_row * 4 + h4 * 2 - 1
    midX = mi_col * 4 + w4 * 2 - 1
    suy, sux = midY * 8, midX * 8
    duy, dux = suy + mv[0], sux + mv[1]
    a00 = a01 = a11 = bx0 = bx1 = by0 = by1 = 0

    def lsp(a, b):
        return ((a * b) >> 2) + (a + b)
    for c in cands:
        sy, sx = c[0] - suy, c[1] - sux
        dy, dx = c[2] - duy, c[3] - dux
        if abs(sx - dx) < LS_MV_MAX and abs(sy - dy) < LS_MV_MAX:
            a00 += lsp(sx, sx) + 8
            a01 += lsp(sx, sy) + 4
            a11 += lsp(sy, sy) + 8
            bx0 += lsp(sx, dx) + 8
            bx1 += lsp(sy, dx) + 4
            by0 += lsp(sx, dy) + 4
            by1 += lsp(sy, dy) + 8
    return (a00, a01, a11, bx0, bx1, by0, by1), midX, midY


def s16(v):
    return v - 65536 if v >= 32768 else v


def s24(v):
    return v - (1 << 24) if v >= (1 << 23) else v


async def run(dut, rng, mode, sums, mv, midx, midy, gm, cut=None):
    """One start. The result, or None when a reset cut it off after `cut` clocks."""
    if mode:                                             # noise on what the mode does not use
        sums = [rng.getrandbits(32) - (1 << 31) for _ in range(7)]; mv = (rng.getrandbits(16), rng.getrandbits(16)); midx, midy = rng.getrandbits(16), rng.getrandbits(16)
    else:
        gm = [rng.getrandbits(24) for _ in range(6)]
    for name, v in zip(("ls_a00", "ls_a01", "ls_a11", "ls_bx0", "ls_bx1", "ls_by0", "ls_by1"), sums):
        assert -(1 << 31) <= v < (1 << 31), f"sum {name} = {v} outside 32 bits"
        getattr(dut, name).value = v & 0xFFFFFFFF
    dut.mv_row.value = mv[0] & 0xFFFF; dut.mv_col.value = mv[1] & 0xFFFF
    dut.mid_x.value = midx; dut.mid_y.value = midy
    gmv = 0
    for i in range(6):
        gmv |= (gm[i] & 0xFFFFFF) << (24 * i)
    dut.gm_p.value = gmv
    dut.mode.value = mode
    dut.start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.start.value = 0
    for cyc in range(64):
        assert int(dut.busy.value) == 1, f"not busy {cyc} clocks after the start"
        if cyc == cut:
            dut.rst.value = 1
            await RisingEdge(dut.clk); await Timer(1, "ns")
            dut.rst.value = 0
            for k in range(rng.randint(0, 2)):
                assert not int(dut.busy.value), "busy after a reset"
                await RisingEdge(dut.clk); await Timer(1, "ns")
                assert not int(dut.done.value), "done after a reset"
            return None
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        if int(dut.done.value):
            assert not int(dut.busy.value), "busy with done"
            pv = int(dut.p.value)
            p = [s24((pv >> (24 * i)) & 0xFFFFFF) for i in range(6)]
            sh = tuple(s16(int(getattr(dut, n).value) << 6) for n in ("alpha", "beta", "gamma", "delta"))
            v = int(dut.valid.value)
            for k in range(rng.choice((0, 0, 1, 3))):    # or the next start in this clock
                await RisingEdge(dut.clk); await Timer(1, "ns")
                assert not int(dut.done.value) and not int(dut.busy.value), "done or busy without a start"
            return v, p, sh, cyc
    raise AssertionError("no done")


def model(mv=(0, 0)):
    m = types.SimpleNamespace(Mv=[list(mv)], resolve_divisor=rm.FrameRecon.resolve_divisor)
    m.setup_shear = lambda wp: rm.FrameRecon.setup_shear(m, wp)
    m.warp_from_sums = lambda *a: rm.FrameRecon.warp_from_sums(m, *a)
    return m


def draw_samples(rng):
    """A block, its vector and 1 to 8 samples around it (positions in 1/8 luma samples): the sums, the vector, the centre, the model."""
    mi_size = rng.randint(3, 21)                         # BLOCK_8X8 and up (warp needs w, h >= 8)
    w4 = T.Num_4x4_Blocks_Wide[mi_size]; h4 = T.Num_4x4_Blocks_High[mi_size]
    mi_row, mi_col = rng.randint(0, 300), rng.randint(0, 500)
    mv = (rng.randint(-2048, 2047), rng.randint(-2048, 2047))
    midY = mi_row * 4 + h4 * 2 - 1
    midX = mi_col * 4 + w4 * 2 - 1
    n = rng.randint(1, 8)
    cands = []
    for _ in range(n):
        # neighbour centres within a couple of block sizes, their MVs near the block's (or wild)
        cy = midY * 8 + rng.randint(-8 * (h4 * 4 + 64), 8 * (h4 * 4 + 64))
        cx = midX * 8 + rng.randint(-8 * (w4 * 4 + 64), 8 * (w4 * 4 + 64))
        spread = 32 if rng.random() < 0.7 else 600
        cands.append([cy, cx, cy + mv[0] + rng.randint(-spread, spread), cx + mv[1] + rng.randint(-spread, spread)])
    m = model(mv)
    m.MiSize, m.MiRow, m.MiCol, m.NumSamples, m.CandList = mi_size, mi_row, mi_col, n, cands
    rm.FrameRecon.warp_estimation(m)
    sums, midx, midy = ls_sums(cands, mi_size, mi_row, mi_col, mv)
    return sums, mv, midx, midy, m


def draw_sums(rng):
    """The sums themselves: more than samples can give, less than the 64-bit products can take (numerator < 2^47, divFactor <= 2^14)."""
    def num(bits):
        return rng.choice((-1, 1)) * (rng.getrandbits(rng.randint(1, bits)) if rng.random() < 0.8 else (1 << rng.randint(0, bits)) - rng.randint(0, 1))
    k = rng.random(); a00, a01, a11 = abs(num(23)), num(23), abs(num(23))
    if k < 0.15:                                         # singular
        g, x, y = rng.randint(0, 40), rng.randint(-400, 400), rng.randint(-400, 400)
        a00, a01, a11 = g * x * x, g * x * y, g * y * y
    elif k < 0.3:                                        # a determinant next to 0
        a00, a01, a11 = rng.randint(0, 5), rng.randint(-3, 3), rng.randint(0, 5)
    s = [a00, a01, a11, num(23), num(23), num(23), num(23)]
    if 0.15 <= k < 0.24:                                 # ... and the fit exact: B = A is the identity, whatever the shift
        s[3:] = [a00, a01, a01, a11]
    if k > 0.6:                                          # B near A: parameters near the identity, inside the clamps
        d = lambda: rng.randint(-(1 << rng.randint(0, 12)), 1 << rng.randint(0, 12)) / 65536
        c, e, f, g = d(), d(), d(), d()
        s[3:] = [round(a00 * (1 + c) + a01 * e), round(a01 * (1 + c) + a11 * e), round(a01 * (1 + g) + a00 * f), round(a11 * (1 + g) + a01 * f)]
    mv = (rng.getrandbits(16) - 32768, rng.getrandbits(16) - 32768); mid = (rng.getrandbits(rng.choice((4, 12, 16))), rng.getrandbits(rng.choice((4, 12, 16))))
    m = model(mv)
    m.warp_from_sums([[s[0], s[1]], [s[1], s[2]]], s[3:5], s[5:7], *mid)
    return s, mv, *mid, m


def draw_global(rng):
    """(kind, parameters)"""
    k = rng.random()
    if k < 0.25:
        w = 1 << (13 if rng.random() < 0.3 else 11); t = 1 << 20
        return "near", [rng.randint(-t, t), rng.randint(-t, t)] + [rng.randint(-w, w) + 65536 * (i in (0, 3)) for i in range(4)]
    if k < 0.4:
        r = lambda n: rng.choice((-n, n, rng.randint(-n, n)))
        return "header", [r(1 << 22), r(1 << 22), 65536 + r(8192), r(8192), r(8192), 65536 + r(8192)]
    if k < 0.7:                                         # in steps of 64: 4 |a| + 7 |b| = 1024 or less by a step, or 4 |c| + 4 |d|
        sg = lambda v: rng.choice((-1, 1)) * v; j = lambda: rng.randint(-31, 31)
        if rng.random() < 0.5:
            q = rng.randint(0, 36); b, a = 4 * q, 256 - 7 * q - rng.randint(0, 1); c, d = rng.randint(0, 40), rng.randint(0, 40)
        else:
            c = rng.randint(0, 256); d = max(0, 256 - c - rng.randint(0, 1)); a, b = rng.randint(0, 60), rng.randint(0, 60)
        p2, p3 = 65536 + sg(a) * 64 + j(), sg(b) * 64 + j(); p4 = round((sg(c) * 64 + j()) * p2 / 65536)
        return "edge", [rng.randint(-99, 99), rng.randint(-99, 99), p2, p3, p4, 65536 + sg(d) * 64 + j() + round(p3 * p4 / p2)]
    if k < 0.8:                                          # one parameter a little beyond a power of two: a clamp that drops a bit of what it compares
        g = [0, 0, 65536, rng.randint(-99, 99), rng.randint(-99, 99), 65536]
        g[rng.randint(3, 5)] = rng.choice((-1, 1)) * (1 << rng.randint(14, 22)) + rng.randint(-20000, 20000)
        return "wild", g
    g = [rng.getrandbits(24) - (1 << 23) for _ in range(6)]
    for i in (3, 4, 5):
        g[i] >>= rng.choice((0, 6, 9, 14))
    g[2] = (g[2] >> rng.choice((0, 0, 4, 8, 13, 16, 19, 21))) or 1
    return "wild", g


@cocotb.test()
async def warp_setup_vs_model(dut):
    iters = int(os.environ.get("WS_ITERS", "300"))
    rng = random.Random(int(os.environ.get("WS_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1; dut.start.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.rst.value = 0
    await RisingEdge(dut.clk); await Timer(1, "ns")
    assert not int(dut.busy.value) and not int(dut.done.value), "busy or done after the reset"
    stats = dict.fromkeys(("local", "local_valid", "sums", "sums_valid", "singular", "global", "global_valid", "edge", "edge_valid", "wild", "resets", "cycles_max"), 0)
    for it in range(iters):
        mode = int(rng.random() >= 0.6)
        if not mode:
            from_sums = rng.random() < 0.45
            sums, mv, midx, midy, m = (draw_sums if from_sums else draw_samples)(rng)
            exp_p = m.LocalWarpParams if m.LocalValid else None
            exp_valid, *exp_sh = m.setup_shear(exp_p) if m.LocalValid else (0, None)
            what = f"iter {it} local (sums {sums}, mv {mv}, centre {midx} {midy})"; gm = None
            stats["singular"] += not m.LocalValid; stats["sums"] += from_sums; stats["sums_valid"] += from_sums and exp_valid
            stats["local"] += 1; stats["local_valid"] += exp_valid
        else:
            kind, gm = draw_global(rng); exp_p = gm; exp_valid, *exp_sh = model().setup_shear(gm); sums = mv = midx = midy = None
            what = f"iter {it} global, {kind} ({gm})"
            stats["global"] += 1; stats["global_valid"] += exp_valid
            if kind in stats: stats[kind] += 1
            if kind == "edge": stats["edge_valid"] += exp_valid
        if rng.random() < 0.04:
            if await run(dut, rng, mode, sums, mv, midx, midy, gm, rng.randint(0, 6 if mode else 36)) is None:
                stats["resets"] += 1
        v, p, sh, cyc = await run(dut, rng, mode, sums, mv, midx, midy, gm)
        assert v == exp_valid, f"{what}: valid {v}, model {exp_valid}; p {p}, model {exp_p}; shear {sh}, model {exp_sh}"
        if exp_p is not None:                            # without a fit there are no parameters; with an invalid shear nobody reads them, but they are defined
            assert p == exp_p, f"{what}: parameters {p}, model {exp_p}"
            # the ports have 10 bits: +32768, from 32737 and up rounded, wraps; such a shear is never valid (4 x 32768 is over the limit)
            exp_sh = tuple(s16(x & 0xFFFF) for x in exp_sh)
            assert sh == exp_sh, f"{what}: shear {sh}, model {exp_sh} (p {p})"
        stats["cycles_max"] = max(stats["cycles_max"], cyc)
    dut._log.info(f"OK: {stats}")
