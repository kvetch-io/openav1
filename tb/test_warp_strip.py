"""rtl/warp_strip.sv against 7.11.3.5: for a warped strip of any size the patch it asks for must hold the 15 x 15 reference
samples of every 8 x 8 (positions worked out here one by one from the matrix, as block_warp does), begin at the least of
them, and give the first 8 x 8's place and the steps to all the others; fit must say 64 x 64 exactly when no place
of the strip can need more than 72 columns or rows. 4:2:0, 4:2:2 and 4:4:4, matrices over the whole range 5.9.25 / 7.11.3.8
allow with a valid shear, matrices one step under and over the limit of fit. Env: WS_ITERS (default 20000), WS_SEED."""
import os
import random
import types
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

import recon_model as rm

FAKE = types.SimpleNamespace(resolve_divisor=rm.FrameRecon.resolve_divisor)


def matrix(rng, kind):
    """m2 .. m5 with a valid shear. wide: the whole range; near: around the identity; under / over: ec or er of the 4:2:0
    planes exactly at the limit / one step above it."""
    while True:
        if kind == "wide":
            e = lambda: rng.choice([-8192, 8192, rng.randint(-8192, 8192)])  # noqa: E731
            m = [65536 + e(), e(), e(), 65536 + e()]
        elif kind == "near":
            m = [65536 + rng.randint(-1500, 1500), rng.randint(-1500, 1500), rng.randint(-1500, 1500), 65536 + rng.randint(-1500, 1500)]
        else:
            a, b = rng.randint(-1170, 1170), rng.randint(-1170, 1170)
            m = [65536 + 1170 - abs(a), a, b, 65536 + 1170 - abs(b)]
            if kind == "over":
                m[rng.choice([0, 3])] += 1
        if rm.FrameRecon.setup_shear(FAKE, [0, 0] + m)[0]:
            return m


@cocotb.test()
async def warp_strip_vs_spec(dut):
    rng = random.Random(int(os.environ.get("WS_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    largest, stats = {}, {"fit": 0, "no fit": 0, "72": 0, "73": 0, "outside": 0}
    for it in range(int(os.environ.get("WS_ITERS", "20000"))):
        ssx, ssy = rng.choice([(0, 0), (1, 1), (1, 0)])
        kind = rng.choice(["wide", "wide", "near", "under", "over"])
        ms = [[rng.randint(-(1 << 23), (1 << 23) - 1) for _ in range(2)] + matrix(rng, kind) for _ in range(2)]
        l = rng.randint(0, 1); m = ms[l]
        for a in range(2):
            for b in range(6):
                dut.m[a][b].value = ms[a][b] & 0xFFFFFF
        dut.sx.value = ssx; dut.sy.value = ssy; dut.l.value = l
        await Timer(1, "ns")
        fits = []
        for a in range(2):                                      # e < 57 in both directions, in exact integers
            q = ms[a]
            ex = 56 * ((q[2] << ssx) + (abs(q[3]) << ssy)); ey = 56 * ((abs(q[4]) << ssx) + (q[5] << ssy))
            fits.append(ex < (57 << 16 << ssx) and ey < (57 << 16 << ssy))
        assert int(dut.fit.value) == fits[0] | fits[1] << 1, f"fit {int(dut.fit.value)}, exact {fits}: {ms} ss {ssx}{ssy}"
        stats["fit" if fits[l] else "no fit"] += 1
        big = rng.random() < 0.6
        w, h = (64, 64) if big else (rng.choice([8, 16, 32, 64]), rng.choice([8, 16, 32, 64]))
        px, py = 8 * rng.randint(0, 511), 8 * rng.randint(0, 287)
        if kind in ("under", "over") and rng.random() < 0.7:     # the place that needs most: the leftmost / topmost 8x8 just before the next sample
            for k, (mc, mr, sc, sr) in enumerate(((m[2], m[3], ssx, ssy), (m[5], m[4], ssy, ssx))):
                srcx, srcy = (px + 4) << ssx, (py + 4) << ssy
                v = (m[2] * srcx + m[3] * srcy) if k == 0 else (m[4] * srcx + m[5] * srcy)
                skew = min(0, 7 * 8 * (mr << sr))
                m[k] += (-1 - (v + m[k] + skew)) % (1 << (16 + sc))
                m[k] = (m[k] + (1 << 23)) % (1 << 24) - (1 << 23)
                dut.m[l][k].value = m[k] & 0xFFFFFF

        def pos(j, i):
            sx, sy = (px + 8 * j + 4) << ssx, (py + 8 * i + 4) << ssy
            return (m[2] * sx + m[3] * sy + m[0]) >> ssx, (m[4] * sx + m[5] * sy + m[1]) >> ssy
        s0 = ((px + 4) << ssx, (py + 4) << ssy)
        dut.sw.value = w // 8; dut.sh.value = h // 8
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.bx.value = (m[2] * s0[0] + m[3] * s0[1] + m[0]) & ((1 << 39) - 1)
        dut.by.value = (m[4] * s0[0] + m[5] * s0[1] + m[1]) & ((1 << 39) - 1)
        await Timer(1, "ns")
        at = {(j, i): pos(j, i) for i in range(h // 8) for j in range(w // 8)}
        x0, y0 = min(a[0] >> 16 for a in at.values()) - 7, min(a[1] >> 16 for a in at.values()) - 7
        cols, rows = max(a[0] >> 16 for a in at.values()) + 8 - x0, max(a[1] >> 16 for a in at.values()) + 8 - y0
        n = max(w, h)
        key = (f"{ssx}{ssy}", n)
        largest[key] = max(largest.get(key, (0, 0))[0], cols), max(largest.get(key, (0, 0))[1], rows)
        if n < 64 or fits[l]:
            assert cols <= 72 and rows <= 72, f"{w}x{h} fit {fits[l]} needs {cols} x {rows}: {m}"
        stats["72"] += cols == 72 or rows == 72; stats["73"] += cols == 73 or rows == 73
        stats["outside"] += x0 < 0 or y0 < 0
        sg = lambda v, b: v - (1 << b) if v >> (b - 1) else v  # noqa: E731
        got = (sg(int(dut.x0.value), 17) - 3, sg(int(dut.y0.value), 17) - 3)
        assert got == (sg(x0 & 0x1FFFF, 17), sg(y0 & 0x1FFFF, 17)), f"iter {it}: patch at {got}, expected {(x0, y0)}"
        assert (int(dut.w.value) + 8, int(dut.h.value) + 7) == (cols, rows), f"iter {it}: {int(dut.w.value) + 8} x {int(dut.h.value) + 7}, expected {cols} x {rows}"
        dxc, dyc = (8 << 16) + 8 * sg(int(dut.dxc.value), 15), 4 * sg(int(dut.dyc.value), 17)
        dxr, dyr = 4 * sg(int(dut.dxr.value), 16), (8 << 16) + 8 * sg(int(dut.dyr.value), 15)
        if cols <= 72 and rows <= 72:
            for (j, i), a in at.items():
                e = (int(dut.wx.value) + j * dxc + i * dxr, int(dut.wy.value) + j * dyc + i * dyr)
                assert e == (a[0] - ((x0 + 7) << 16), a[1] - ((y0 + 7) << 16)), f"iter {it}: 8x8 ({j},{i}) at {e}"
    assert all(stats.values()), f"a case never came up: {stats}"
    dut._log.info(f"OK: {stats}; largest columns x rows by (subsampling, strip): {dict(sorted(largest.items()))}")
