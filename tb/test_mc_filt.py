"""Fuzz the motion compensation filter (rtl/mc_filt.sv) against tb/recon_model.py's block_inter_prediction and the
compound blend of predict_inter (7.11.3.1 AVERAGE / DISTANCE).

Random reference pictures, unit positions that cross every picture edge (the testbench does ref_fetch's job: it
writes the clamped patch), all interpolation filters and phases, unit sizes 2 .. 64 (chroma of a 4xN luma block
predicts 2-wide units), 8 / 10-bit, single predictions and compound AVERAGE / DISTANCE blends with every
Quant_Dist weight pair; scaled references (steps 64 .. 2048, units <= 32 x 32) on a share
MC_SCALED (default 0.4) of the units. Env: MC_ITERS (default 200), MC_SEED.

HW8=2 (the build parameter, tb/runner.py): the patch port takes up to eight words a cycle; the writers here then
deliver octets, quads from a word that is a multiple of 4 and single words, and the chased writer whole octets.
MC_TRACE=1: a digest of the output ports clock by clock in each test's last line (tb/port_trace.py; with MC_SCALED=0 no run is scaled); MC_TRACE=valid: of the
outputs under their valid only.
"""
import os
import random
import types
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

import recon_model as rm
import intra_model as im
import av1_tables as T
from port_trace import PortTrace

SIZES = [2, 4, 8, 16, 32, 64]
NWC = 8 if os.environ.get("HW8", "0") == "2" else 4        # patch words a cycle (mc_filt HW8)
OUT_PORTS = ["busy", "h_ready", "done", "done_tag", "v_active", "perf_flags", "h_chase", "h_seq", "h_buf_busy",
             "out_valid", "out_tag", "out_x", "out_y", "out_pix4", "out_mask", "out_pair", "out_valid_b", "out_pix4_b", "out_wide", "out_n", "out_pix16"]


LIMITS = ("s32x32", "w32_step64", "w32_step2048", "h32_step64", "h32_step2048")


def count_limits(stats, w, h, xs, ys):
    """Scaled runs at mc_filt's limits: 32 x 32, and 32 across or down with the smallest or the largest step in that direction."""
    if (xs, ys) != (1024, 1024):
        for k, hit in zip(LIMITS, (w == h == 32, w == 32 and xs == 64, w == 32 and xs == 2048, h == 32 and ys == 64, h == 32 and ys == 2048)):
            stats[k] += hit


def port_trace(dut):
    return PortTrace(dut, OUT_PORTS, valid_view if os.environ["MC_TRACE"] == "valid" else None) if os.environ.get("MC_TRACE") else None


def valid_view(v):
    """the outputs that mean something: a word under its valid, of a wide entry the words it has, of out_pair this list's sums (the
    parked half is for the pair runs only, which the bench compares with the model)"""
    r = [v[n] for n in OUT_PORTS[:10]] + [v["out_valid_b"], v["out_wide"]]
    if v["out_valid"]:
        sums = [v["out_pair"] >> (17 * 4) & ((1 << 68) - 1)]
        r += [v["out_tag"], v["out_x"], v["out_y"], v["out_mask"], v["out_n"] if v["out_wide"] else 0, v["out_pix4"], *sums]
        r += [v["out_pix4_b"] if v["out_valid_b"] else 0]
        r += [v["out_pix16"] & ((1 << (4 * PW * (v["out_n"] + 1))) - 1) if v["out_wide"] else 0]
    return r


def trace_line(tr):
    return f"; {tr.line()}" if tr else ""


def model_pred(ref, refW, refH, x0, y0, xf, yf, xs, ys, w, h, interp_x, interp_y, bd, compound):
    """block_inter_prediction of the model on reference plane `ref` (rows of ints), unit at position
    (x0 * 1024 + xf, y0 * 1024 + yf) in 1/1024 samples with steps (xs, ys) (1024 = unscaled), as predict_inter
    calls it after motion_vector_scaling."""
    fake = types.SimpleNamespace(h=types.SimpleNamespace(subsampling_x=0, subsampling_y=0, BitDepth=bd),
                                 InterpFilters=[[[interp_y, interp_x]]])
    r0 = 3 + (2 if bd == 12 else 0)
    r1 = 7 if compound else (11 - (2 if bd == 12 else 0))
    sx = (x0 << 10) + xf
    sy = (y0 << 10) + yf
    return rm.FrameRecon.block_inter_prediction(fake, 0, [ref], sx, sy, xs, ys, w, h, 0, 0, refW, refH, r0, r1)


STRIPS = os.environ.get("HW8", "0") == "2"             # a warp run is a strip of up to 64 x 64 (mc_filt HW8 = 2, K60-275), else one 8 x 8
WARP_STATS = {"runs": 0, "8x8s": 0, "wider than 32": 0, "72 columns": 0, "72 rows": 0, "clamped": 0}


def random_warp_params(rng):
    """Affine parameters with a valid shear (setup_shear), identity-ish with random translation."""
    fake = types.SimpleNamespace(resolve_divisor=rm.FrameRecon.resolve_divisor)
    while True:
        wide = rng.random() < 0.3
        r = (1 << 13) if wide else (1 << 10)
        params = [rng.randint(-(1 << 19), (1 << 19)), rng.randint(-(1 << 19), (1 << 19)),
                  65536 + rng.randint(-r, r), rng.randint(-r, r), rng.randint(-r, r), 65536 + rng.randint(-r, r)]
        valid, alpha, beta, gamma, delta = rm.FrameRecon.setup_shear(fake, params)
        if valid:
            return params, (alpha, beta, gamma, delta)


def warp_size(rng):
    """(w, h) of a warp run: with strips 8 .. 64 each way."""
    return (rng.choice([8, 16, 32, 64]), rng.choice([8, 16, 32, 64])) if STRIPS else (8, 8)


def limit_params(rng):
    """A matrix at the edge of what a 64 x 64 strip may have (rtl/warp_strip.sv: m2 - 1 + |m3| <= 1170 / 65536, rows the same)."""
    fake = types.SimpleNamespace(resolve_divisor=rm.FrameRecon.resolve_divisor)
    while True:
        a, b = rng.randint(-1170, 1170), rng.randint(-1170, 1170)
        params = [rng.randint(-(1 << 19), (1 << 19)), rng.randint(-(1 << 19), (1 << 19)), 65536 + 1170 - abs(a), a, b, 65536 + 1170 - abs(b)]
        valid, *shear = rm.FrameRecon.setup_shear(fake, params)
        if valid:
            return params, tuple(shear)


def warp_strip(rng, ref, W, H, w, h, bd, compound):
    """A warped strip of w x h somewhere in a plane (luma, or chroma of 4:2:0 / 4:2:2), its projection inside the W x H
    reference plane or across its edges. The matrix comes from random_warp_params / limit_params, again until every 8x8's
    samples lie in 72 x 72 (which recon_top makes sure of by the strip's size). Returns its patch as a request (x0, y0, rw,
    rh: ref_fetch's x0 - 3, y0 - 3, w, h), the run's parameters (shear, w_x, w_y, w_dxc, w_dyc, w_dxr, w_dyr) and
    block_warp's prediction, 8x8 by 8x8."""
    ssx, ssy = rng.choice([(0, 0), (1, 1), (1, 1), (1, 0)])
    plane = 1 if ssx else 0
    while True:
        params, shear = limit_params(rng) if max(w, h) == 64 and rng.random() < 0.4 else random_warp_params(rng)
        px, py = 8 * rng.randint(0, 12), 8 * rng.randint(0, 12)

        def pos(j, i):
            sx, sy = (px + 8 * j + 4) << ssx, (py + 8 * i + 4) << ssy
            return ((params[2] * sx + params[3] * sy + params[0]) >> ssx, (params[4] * sx + params[5] * sy + params[1]) >> ssy)
        for k, lim, size in ((0, W, w), (1, H, h)):      # the projection back near the picture
            c = pos(0, 0)[k] >> 16
            params[k] += (rng.randint(-size - 12, lim + 12) - c) << (16 + (ssy if k else ssx))
        at = [pos(j, i) for i in range(h // 8) for j in range(w // 8)]
        x0, y0 = min(a[0] >> 16 for a in at) - 7, min(a[1] >> 16 for a in at) - 7
        cols, rows = max(a[0] >> 16 for a in at) + 8 - x0, max(a[1] >> 16 for a in at) + 8 - y0
        if cols <= 72 and rows <= 72:
            break
    r0 = 3 + (2 if bd == 12 else 0)
    r1 = 7 if compound else (11 - (2 if bd == 12 else 0))
    lw, lh = ((W - 1) << ssx) + 1, ((H - 1) << ssy) + 1    # a luma size whose plane is W x H
    fake = types.SimpleNamespace(h=types.SimpleNamespace(subsampling_x=ssx, subsampling_y=ssy, BitDepth=bd), resolve_divisor=rm.FrameRecon.resolve_divisor)
    fake.setup_shear = lambda wp: rm.FrameRecon.setup_shear(fake, wp)
    pred = [[0] * w for _ in range(h)]
    for i in range(h // 8):
        for j in range(w // 8):
            rm.FrameRecon.block_warp(fake, params, plane, [None, ref] if plane else [ref], lw, lh, px, py, i, j, w, h, pred, r0, r1)
    half = ssx and not ssy
    run = (shear, at[0][0] - ((x0 + 7) << 16), at[0][1] - ((y0 + 7) << 16), params[2] - 65536, params[4] * (4 if half else 2), params[3] * (1 if half else 2), params[5] - 65536)
    WARP_STATS["runs"] += 1; WARP_STATS["8x8s"] += len(at); WARP_STATS["wider than 32"] += max(w, h) > 32
    WARP_STATS["72 columns"] += cols == 72; WARP_STATS["72 rows"] += rows == 72
    WARP_STATS["clamped"] += x0 < 0 or y0 < 0 or x0 + cols > W or y0 + rows > H
    return dict(x0=x0 + 3, y0=y0 + 3, rw=4 * ((cols + 3) // 4) - 8, rh=rows - 7, warp=run, pred=pred, params=params)


def drive_warp(dut, warp, p="w_"):
    """The warp ports of mc_filt (p = "w_") or mc_lane ("q_")."""
    shear, wx, wy, dxc, dyc, dxr, dyr = warp
    names = ("w_alpha", "w_beta", "w_gamma", "w_delta") if p == "w_" else ("q_wa", "q_wb", "q_wg", "q_wd")
    for n, v in zip(names, shear):
        getattr(dut, n).value = (v >> 6) & 0x3FF            # the ports are in units of 64
    for n, v, b in (("x", wx, 22), ("y", wy, 22), ("dxc", dxc, 15), ("dyc", dyc, 17), ("dxr", dxr, 16), ("dyr", dyr, 15)):
        getattr(dut, ("q_w" if p == "q_" and n in "xy" else p) + n).value = v & ((1 << b) - 1)


def patch_extent(w, h, xs, ys):
    """(rows, words) of the patch mc_filt reads: rows = intermediateHeight, words = ceil(cols / 4) with
    cols = (((w - 1) xs + 1023) >> 10) + 8, at least the unscaled ngrp + 2."""
    rows = (((h - 1) * ys + 1023) >> 10) + 8
    cols = (((w - 1) * xs + 1023) >> 10) + 8
    words = max(((w + 3) >> 2) + 2, (cols + 3) >> 2)
    assert rows <= 72 and words <= 18, f"patch {rows} rows x {words} words: scaled units must be <= 32 x 32"
    return rows, words


def unscaled_phases(rng):
    """(fx, fy) of an unscaled vector: each phase is 0 (a whole-sample part) four times in ten, else any of the 16."""
    ph = lambda: 0 if rng.random() < 0.4 else rng.randint(0, 15)  # noqa: E731
    return (ph() << 6) | 32, (ph() << 6) | 32


def pick_trim(rng, fx, fy):
    """mc_filt's trim for an unscaled run: bit 0 (x) / bit 1 (y) may be set where the phase is 0 (recon_top sets both
    whenever it can; a run with phase 0 and the full patch must work as well). MC_NOTRIM=1: never."""
    if os.environ.get("MC_NOTRIM"):
        return 0
    t = 0
    if (fx >> 6) == 0 and rng.random() < 0.8:
        t |= 1
    if (fy >> 6) == 0 and rng.random() < 0.8:
        t |= 2
    return t


TRIM_RUNS = [0, 0, 0, 0]


def reference(rng, refW, refH, mx):
    """A reference picture: noise, or (four in ten) samples at the two ends of the range in runs of 1 to 6, whose edges the sharp filter
    overshoots: negative sums, sums above the largest sample, and compound intermediates beyond 16 bits, which noise hardly gives (AV1-30)."""
    if rng.random() < 0.6:
        return [[rng.randint(0, mx) for _ in range(refW)] for _ in range(refH)]
    def line(n):
        o = []
        while len(o) < n:
            o += [rng.choice([0, 1])] * rng.randint(1, 6)
        return o[:n]
    a, b = line(refW), line(refH)
    return [[mx if x ^ y else 0 for x in a] if rng.random() < 0.9 else [rng.choice([0, mx]) for _ in range(refW)] for y in b]


async def watch(dut):
    """What reconstruction takes from the status outputs, every clock: busy from the clock after a start to the last done, and low again within
    16 clocks; v_active in the clock before every output word; no first word of a run out of a clock with out_wait, none at all with v_hold."""
    alive, idle, first, before = 0, 0, True, 0
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()                                   # the inputs as this clock took them (they change after it), the outputs behind it
        if int(dut.rst.value):
            alive, idle, first = 0, 0, True
            continue
        done, valid = int(dut.done.value), int(dut.out_valid.value)
        alive += int(dut.start.value) - done
        idle = 0 if alive else idle + 1
        busy, active = int(dut.busy.value), int(dut.v_active.value)
        assert busy if alive else idle < 16 or not (busy or active), f"busy {busy}, v_active {active} with {alive} runs alive, {idle} clocks idle"
        if valid:
            assert before, "an output word without v_active in the clock before"
            assert not int(dut.v_hold.value), "an output word out of a clock with v_hold"
            assert not (first and int(dut.out_wait.value)), "the first word of a run out of a clock with out_wait"
            first = False
        if done:
            first = True
        before = active


JUNK = random.Random(292)


def junk(dut, more=False):
    """The run's parameters are sampled at start: from the clock after it the ports say something else (K60-292). more: those too that only start_when_ready sets."""
    r = JUNK
    for p, v in dict(lst=r.randrange(2), w=r.choice([2, 4, 8, 16, 32, 64]), h=r.choice([2, 4, 8, 16, 32, 64]), trim=r.randrange(4),
                     interp_x=r.randrange(4), interp_y=r.randrange(4), x_frac0=r.randrange(1024), y_frac0=r.randrange(1024), x_step=r.randint(64, 2048), y_step=r.randint(64, 2048),
                     warp=r.randrange(2), bit_depth=r.choice([8, 10]), mode=r.randrange(5), wt0=r.randrange(17), wt1=r.randrange(17),
                     **(dict(rbuf=r.randrange(2), run_tag=r.randrange(4), direct=r.randrange(2), wide=r.randrange(2)) if more else {})).items():
        getattr(dut, p).value = v


async def write_patch(dut, lst, ref, refW, refH, x0, y0, w, h, xs=1024, ys=1024, trim=0):
    """The clamped patch, the way the two writers deliver it: up to four words a cycle from a word that is a multiple
    of 4 (ref_fetch: patch_n + 1 words on patch_dq) or single words (the block-copy loader), chosen per row; the lanes
    of patch_dq beyond the words written carry noise. With HW8 a row of several-word writes is, half the time, written
    up to eight words a cycle from a word that is a multiple of 8 (a write cut short is followed by single words to
    the next multiple of 4, then a quad)."""
    rows, words = patch_extent(w, h, xs, ys)
    xb = x0 - 3
    if trim & 1:                                          # no margin in x: ngrp words from column x0
        words, xb = (w + 3) >> 2, x0
    def word(srow, w4):
        v = 0
        for l in range(4):
            v |= srow[im.clip3(0, refW - 1, xb + 4 * w4 + l)] << (PW * l)
        return v
    for r in (range(3, h + 3) if trim & 2 else range(rows)):   # no margin in y: the unit's own rows
        srow = ref[im.clip3(0, refH - 1, y0 - 3 + r)]
        quads = random.random() < 0.7
        octets = NWC == 8 and random.random() < 0.5
        w4 = 0
        while w4 < words:
            n = min(4, words - w4) if quads and w4 % 4 == 0 else 1
            if n > 1 and octets and w4 % 8 == 0:
                n = min(8, words - w4)
            if n > 1 and random.random() < 0.15:
                n = random.randint(1, n)                 # a shorter write: the rest of the quad follows as single words
            dq = random.getrandbits(4 * PW * NWC) & ~((1 << (4 * PW * n)) - 1)
            for j in range(n):
                dq |= word(srow, w4 + j) << (4 * PW * j)
            dut.patch_we.value = 1; dut.patch_list.value = lst; dut.patch_row.value = r; dut.patch_w4.value = w4
            dut.patch_n.value = n - 1
            dut.patch_dq.value = dq
            await RisingEdge(dut.clk)
            w4 += n
    dut.patch_n.value = 0
    dut.patch_we.value = 0
    await Timer(1, "ns")


async def run(dut, lst, w, h, interp_x, interp_y, xf, yf, bd, mode, wt0, wt1, xs=1024, ys=1024, warp=None, trim=0):
    dut.lst.value = lst; dut.w.value = w; dut.h.value = h; dut.trim.value = trim
    TRIM_RUNS[trim] += 1
    dut.interp_x.value = interp_x; dut.interp_y.value = interp_y
    dut.x_frac0.value = xf; dut.y_frac0.value = yf; dut.x_step.value = xs; dut.y_step.value = ys
    if warp is None:
        dut.warp.value = 0
    else:
        dut.warp.value = 1
        drive_warp(dut, warp)
    dut.bit_depth.value = bd; dut.mode.value = mode; dut.wt0.value = wt0; dut.wt1.value = wt1
    dut.start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.start.value = 0; junk(dut)
    got = [[None] * w for _ in range(h)]
    n = 0
    cycles = 0
    while True:
        await RisingEdge(dut.clk)
        cycles += 1
        await ReadOnly()
        if int(dut.out_valid.value):
            x, y = int(dut.out_x.value), int(dut.out_y.value)
            v4 = int(dut.out_pix4.value)
            pr = int(dut.out_pair.value)
            m = int(dut.out_mask.value)
            for l in range(4):
                if (m >> l) & 1:
                    assert x + l < w and y < h, f"output outside the unit: ({x + l}, {y}) in {w}x{h}"
                    assert got[y][x + l] is None, f"({x + l}, {y}) written twice"
                    if mode == 4:
                        s0 = (pr >> (17 * l)) & 0x1FFFF
                        s1 = (pr >> (68 + 17 * l)) & 0x1FFFF
                        got[y][x + l] = (s0 - (1 << 17) if s0 >> 16 else s0, s1 - (1 << 17) if s1 >> 16 else s1)
                    else:
                        got[y][x + l] = (v4 >> (PW * l)) & PMASK
                    n += 1
        if int(dut.done.value):
            break
        await Timer(1, "ns")
        assert cycles < 40000, "no done"
    await Timer(1, "ns")
    return got, n, cycles


@cocotb.test()
async def mc_filt_vs_model(dut):
    iters = int(os.environ.get("MC_ITERS", "200"))
    seed = int(os.environ.get("MC_SEED", "1"))
    rng = random.Random(seed); random.seed(seed)           # (the patch writer draws from the module's own generator)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1
    dut.patch_we.value = 0; dut.patch_n.value = 0; dut.start.value = 0; dut.direct.value = 0; dut.wide.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    dut.v_hold.value = 0; dut.out_wait.value = 0
    cocotb.start_soon(watch(dut))
    stats = {"single": 0, "avg": 0, "dist": 0, "pair": 0, "scaled": 0, "warp": 0, "samples": 0, "clamped": 0, **dict.fromkeys(LIMITS, 0)}
    tr = port_trace(dut)
    scaled_share = float(os.environ.get("MC_SCALED", "0.4"))
    warp_share = float(os.environ.get("MC_WARP", "0.3"))
    for it in range(iters + (4 if scaled_share else 0)):
        # the last four: steps just under 2:1 with the sharp filter, unblended. Only there does a group's first lane reach back to the window's third
        # word, and what its last tap adds is gone after the rounding of an ordinary block (K60-292)
        steep = it >= iters
        bd = rng.choice([8, 10, 10])
        mx = (1 << bd) - 1
        w, h = rng.choice(SIZES), rng.choice(SIZES)
        # warped motion (7.11.3.5): a strip per run, every list through its own affine parameters
        use_warp = rng.random() < warp_share
        if use_warp:
            w, h = warp_size(rng)
        # scaled references (7.11.3.3): steps 64 .. 2048 per axis (1/16x .. 2x), units <= 32 x 32
        if not use_warp and rng.random() < scaled_share:
            pick = lambda: rng.choice([1024, rng.randint(64, 2048), rng.randint(512, 2048), 2048, 64])  # noqa: E731
            xs, ys = pick(), pick()
            if xs == 1024 and ys == 1024:
                ys = 1536
            w, h = min(w, 32), min(h, 32)                      # recon_top's strips of a scaled reference; mc_filt stops at larger ones
        else:
            xs, ys = 1024, 1024
        kind = rng.choice(["single", "single", "avg", "dist", "pair"])
        if steep: use_warp, w, h, xs, ys, kind = False, 32, 32, rng.randint(1800, 2047), rng.randint(512, 2048), "pair"
        compound = kind != "single"
        r0 = 3 + (2 if bd == 12 else 0)
        r1 = 7 if compound else (11 - (2 if bd == 12 else 0))
        post = 14 - r0 - r1
        refW, refH = rng.randint(8, 80), rng.randint(8, 80)
        if steep: refW = 80
        preds = []
        for lst in range(2 if compound else 1):
            ref = [[rng.randint(0, mx) for _ in range(refW)] for _ in range(refH)] if steep else reference(rng, refW, refH, mx)
            # positions: inside, or crossing any edge (clamping = edge replication)
            x0 = rng.randint(-12, refW + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refW - w))
            y0 = rng.randint(-12, refH + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refH - h))
            if x0 - 3 < 0 or x0 + w + 4 > refW or y0 - 3 < 0 or y0 + h + 4 > refH:
                stats["clamped"] += 1
            trim = 0
            if xs == 1024 and ys == 1024:
                fx, fy = unscaled_phases(rng)                                             # the phases of an unscaled MV
                trim = 0 if use_warp else pick_trim(rng, fx, fy)
            else:
                fx, fy = rng.randint(0, 1023), rng.randint(0, 1023)
            interp_x, interp_y = rng.randint(0, 3), rng.randint(0, 3)
            if steep: x0, interp_x = 0, 2
            warp = None
            if use_warp:
                ws = warp_strip(rng, ref, refW, refH, w, h, bd, compound)
                warp = ws["warp"]
                await write_patch(dut, lst, ref, refW, refH, ws["x0"], ws["y0"], ws["rw"], ws["rh"])
                preds.append(ws["pred"])
            else:
                await write_patch(dut, lst, ref, refW, refH, x0, y0, w, h, xs, ys, trim)
                preds.append(model_pred(ref, refW, refH, x0, y0, fx, fy, xs, ys, w, h, interp_x, interp_y, bd, compound))
            if compound and lst == 0:
                mode, wt0, wt1 = 1, 0, 0
            elif kind == "avg":
                mode, wt0, wt1 = 2, 0, 0
            elif kind == "dist":
                mode = 3
                row = rng.choice(T.Quant_Dist_Lookup)
                wt0, wt1 = (row[0], row[1]) if rng.random() < 0.5 else (row[1], row[0])
            elif kind == "pair":
                mode, wt0, wt1 = 4, 0, 0
            else:
                mode, wt0, wt1 = 0, 0, 0
            got, n, cycles = await run(dut, lst, w, h, interp_x, interp_y, fx, fy, bd, mode, wt0, wt1, xs, ys, warp, trim)
        # expected (predict_inter's blend lines)
        clip1 = lambda v: 0 if v < 0 else mx if v > mx else v  # noqa: E731
        if kind == "single":
            exp = [[clip1(preds[0][i][j]) for j in range(w)] for i in range(h)]
        elif kind == "avg":
            exp = [[clip1(im.round2(preds[0][i][j] + preds[1][i][j], 1 + post)) for j in range(w)] for i in range(h)]
        elif kind == "dist":
            exp = [[clip1(im.round2(wt0 * preds[0][i][j] + wt1 * preds[1][i][j], 4 + post)) for j in range(w)]
                   for i in range(h)]
        else:
            exp = [[(preds[0][i][j], preds[1][i][j]) for j in range(w)] for i in range(h)]
        assert n == w * h, f"iter {it}: got {n} samples, expected {w * h} ({w}x{h} {kind})"
        for i in range(h):
            for j in range(w):
                assert got[i][j] == exp[i][j], (f"iter {it}: {kind} {w}x{h} bd {bd} interp ({interp_x},{interp_y}) frac "
                                                f"({fx},{fy}) step ({xs},{ys}) warp {use_warp}: ({j},{i}) rtl {got[i][j]} model {exp[i][j]}; "
                                                f"row {got[i][:8]} vs {exp[i][:8]}")
        stats[kind] += 1
        stats["scaled"] += (xs, ys) != (1024, 1024)
        count_limits(stats, w, h, xs, ys)
        stats["warp"] += use_warp
        stats["samples"] += w * h
    dut._log.info(f"OK: {stats}; runs by trim (none, x, y, both) {TRIM_RUNS}{trace_line(tr)}")


# ---------------------------------------------------------------- overlapped runs (2026-11-08)
# Since 2026-11-08 the horizontal pass of run n + 1 overlaps the vertical pass of run n (two sides with a one-run
# handoff, double-buffered strip memory, outputs tagged with run_tag). This test drives the filter the way recon_top
# does: the next run's patch goes into the other patch buffer while a run is in flight, start comes as soon as h_ready,
# and every output word is sorted by its tag and checked against the model when that run's done arrives.

async def write_patch_buf(dut, pb, lst, ref, refW, refH, x0, y0, w, h, xs=1024, ys=1024, trim=0):
    dut.patch_buf.value = pb
    await write_patch(dut, lst, ref, refW, refH, x0, y0, w, h, xs, ys, trim)


async def start_when_ready(dut, lst, w, h, interp_x, interp_y, xf, yf, bd, mode, wt0, wt1, xs, ys, warp, rbuf, tag, direct=0, trim=0):
    """Wait for h_ready, then one start pulse with the run's parameters (the registered handshake recon_top uses)."""
    waited = 0
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.h_ready.value):
            break
        waited += 1
        assert waited < 40000, "h_ready never came"
    await Timer(1, "ns")
    dut.lst.value = lst; dut.w.value = w; dut.h.value = h; dut.trim.value = trim
    TRIM_RUNS[trim] += 1
    dut.interp_x.value = interp_x; dut.interp_y.value = interp_y
    dut.x_frac0.value = xf; dut.y_frac0.value = yf; dut.x_step.value = xs; dut.y_step.value = ys
    if warp is None:
        dut.warp.value = 0
    else:
        dut.warp.value = 1
        drive_warp(dut, warp)
    dut.bit_depth.value = bd; dut.mode.value = mode; dut.wt0.value = wt0; dut.wt1.value = wt1
    dut.rbuf.value = rbuf; dut.run_tag.value = tag; dut.direct.value = int(direct > 0); dut.wide.value = int(direct > 1)
    dut.start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.start.value = 0; junk(dut, True)


class RunCollector:
    """Sorts the output words by tag; at every done pulse the oldest pending run is checked against its expectation."""

    def __init__(self, dut):
        self.dut = dut
        self.pending = []                      # dicts: tag, label, w, h, mode, exp (None for a parked list-0 run)
        self.buckets = {0: [], 1: [], 2: [], 3: []}        # four run tags (recon_top's four run records)
        self.dones = 0
        self.two_word_cycles = 0
        self.wide_cycles = 0
        self.failures = []
        self.overlap_cycles = 0                # cycles with both sides busy
        self.busy_cycles = 0

    async def run(self):
        dut = self.dut
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.out_valid.value):
                self.buckets[int(dut.out_tag.value)].append((int(dut.out_x.value), int(dut.out_y.value), int(dut.out_pix4.value),
                                                            int(dut.out_pair.value), int(dut.out_mask.value)))
                if int(dut.out_wide.value):            # a wide run's entry: the next out_n groups with it, all lanes
                    self.wide_cycles += 1
                    p16 = int(dut.out_pix16.value)
                    if p16 & ((1 << 4 * PW) - 1) != int(dut.out_pix4.value) or int(dut.out_valid_b.value):
                        self.failures.append("a wide entry whose word 0 is not out_pix4, or with out_valid_b")
                    for j in range(1, int(dut.out_n.value) + 1):
                        self.buckets[int(dut.out_tag.value)].append((int(dut.out_x.value) + 4 * j, int(dut.out_y.value),
                                                                    (p16 >> (4 * PW * j)) & ((1 << 4 * PW) - 1), 0, 0xF))
                elif int(dut.out_valid_b.value):       # a direct run's second word of the cycle: the next group, all lanes
                    self.two_word_cycles += 1
                    self.buckets[int(dut.out_tag.value)].append((int(dut.out_x.value) + 4, int(dut.out_y.value),
                                                                int(dut.out_pix4_b.value), 0, 0xF))
            elif int(dut.out_valid_b.value):
                self.failures.append("out_valid_b without out_valid")
            h_busy = int(dut.hst.value) != 0
            v_busy = int(dut.vst.value) != 0
            self.busy_cycles += h_busy or v_busy
            self.overlap_cycles += h_busy and v_busy
            if int(dut.done.value):
                self.dones += 1
                if not self.pending:
                    self.failures.append("done without a pending run")
                else:
                    self.check(self.pending.pop(0))

    def check(self, r):
        words = self.buckets[r["tag"]]
        self.buckets[r["tag"]] = []
        w, h, mode, exp, label = r["w"], r["h"], r["mode"], r["exp"], r["label"]
        if mode == 1:                          # parked list-0 prediction: no output words
            if words:
                self.failures.append(f"{label}: {len(words)} output words from a parked run")
            return
        got = [[None] * w for _ in range(h)]
        n = 0
        for x, y, v4, pr, m in words:
            for l in range(4):
                if (m >> l) & 1:
                    if not (x + l < w and y < h):
                        self.failures.append(f"{label}: output outside the unit ({x + l}, {y})"); return
                    if got[y][x + l] is not None:
                        self.failures.append(f"{label}: ({x + l}, {y}) written twice"); return
                    if mode == 4:
                        s0 = (pr >> (17 * l)) & 0x1FFFF
                        s1 = (pr >> (68 + 17 * l)) & 0x1FFFF
                        got[y][x + l] = (s0 - (1 << 17) if s0 >> 16 else s0, s1 - (1 << 17) if s1 >> 16 else s1)
                    else:
                        got[y][x + l] = (v4 >> (PW * l)) & PMASK
                    n += 1
        if n != w * h:
            self.failures.append(f"{label}: {n} samples, expected {w * h}"); return
        for i in range(h):
            for j in range(w):
                if got[i][j] != exp[i][j]:
                    self.failures.append(f"{label}: ({j},{i}) rtl {got[i][j]} model {exp[i][j]}; row {got[i][:8]} vs {exp[i][:8]}")
                    return


async def random_hold(dut, seed, word):
    """v_hold as recon_top drives it while the transform FSM has the frame memory's ports: up for 1 .. 300 clocks at
    random, a third of the time, and out_wait beside it. No output word may be on its way in the clock after one with v_hold (K60-94)."""
    rng = random.Random(seed)
    dut.out_wait.value = 0
    while True:
        on = rng.random() < 0.5
        for _ in range(rng.choice([1, 2, 5, rng.randint(6, 40), rng.randint(40, 300)]) if on else rng.choice([1, 2, rng.randint(1, 200)])):
            dut.v_hold.value = int(on); dut.out_wait.value = int(rng.random() < 0.3)
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            assert not (on and int(word.value)), "an output word in the clock after v_hold"


@cocotb.test()
async def mc_filt_overlap(dut):
    iters = int(os.environ.get("MC_OVERLAP_ITERS", "150"))
    seed = int(os.environ.get("MC_SEED", "1")) + 1000
    rng = random.Random(seed); random.seed(seed)           # (the patch writer draws from the module's own generator)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1
    dut.patch_we.value = 0; dut.patch_n.value = 0; dut.start.value = 0; dut.direct.value = 0; dut.wide.value = 0; dut.patch_buf.value = 0; dut.rbuf.value = 0; dut.run_tag.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    col = RunCollector(dut)
    cocotb.start_soon(col.run())
    cocotb.start_soon(random_hold(dut, seed + 7, dut.out_valid)); cocotb.start_soon(watch(dut))
    tr = port_trace(dut)
    scaled_share = float(os.environ.get("MC_SCALED", "0.4"))
    warp_share = float(os.environ.get("MC_WARP", "0.3"))
    runs = 0
    stats = {"single": 0, "avg": 0, "dist": 0, "pair": 0, "scaled": 0, "warp": 0, "samples": 0, **dict.fromkeys(LIMITS, 0)}
    for it in range(iters):
        bd = rng.choice([8, 10, 10])
        mx = (1 << bd) - 1
        w, h = rng.choice(SIZES), rng.choice(SIZES)
        use_warp = rng.random() < warp_share
        if use_warp:
            w, h = warp_size(rng)
        if not use_warp and rng.random() < scaled_share:
            pick = lambda: rng.choice([1024, rng.randint(64, 2048), rng.randint(512, 2048), 2048, 64])  # noqa: E731
            xs, ys = pick(), pick()
            if xs == 1024 and ys == 1024:
                ys = 1536
            w, h = min(w, 32), min(h, 32)                      # recon_top's strips of a scaled reference; mc_filt stops at larger ones
        else:
            xs, ys = 1024, 1024
        kind = rng.choice(["single", "single", "avg", "dist", "pair"])
        compound = kind != "single"
        r0 = 3 + (2 if bd == 12 else 0)
        r1 = 7 if compound else (11 - (2 if bd == 12 else 0))
        post = 14 - r0 - r1
        refW, refH = rng.randint(8, 80), rng.randint(8, 80)
        # the expectation first (both lists' predictions), then the runs back to back
        plan = []
        preds = []
        for lst in range(2 if compound else 1):
            ref = reference(rng, refW, refH, mx)
            x0 = rng.randint(-12, refW + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refW - w))
            y0 = rng.randint(-12, refH + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refH - h))
            trim = 0
            if xs == 1024 and ys == 1024:
                fx, fy = unscaled_phases(rng)
                trim = 0 if use_warp else pick_trim(rng, fx, fy)
            else:
                fx, fy = rng.randint(0, 1023), rng.randint(0, 1023)
            interp_x, interp_y = rng.randint(0, 3), rng.randint(0, 3)
            warp = None
            if use_warp:
                ws = warp_strip(rng, ref, refW, refH, w, h, bd, compound)
                x0, y0, warp = ws["x0"], ws["y0"], ws["warp"]
                preds.append(ws["pred"])
            else:
                preds.append(model_pred(ref, refW, refH, x0, y0, fx, fy, xs, ys, w, h, interp_x, interp_y, bd, compound))
            if compound and lst == 0:
                mode, wt0, wt1 = 1, 0, 0
            elif kind == "avg":
                mode, wt0, wt1 = 2, 0, 0
            elif kind == "dist":
                mode = 3
                row = rng.choice(T.Quant_Dist_Lookup)
                wt0, wt1 = (row[0], row[1]) if rng.random() < 0.5 else (row[1], row[0])
            elif kind == "pair":
                mode, wt0, wt1 = 4, 0, 0
            else:
                mode, wt0, wt1 = 0, 0, 0
            plan.append(dict(lst=lst, ref=ref, x0=x0, y0=y0, fx=fx, fy=fy, interp_x=interp_x, interp_y=interp_y,
                             mode=mode, wt0=wt0, wt1=wt1, warp=warp, trim=trim, rw=ws["rw"] if use_warp else 0, rh=ws["rh"] if use_warp else 0))
        clip1 = lambda v: 0 if v < 0 else mx if v > mx else v  # noqa: E731
        if kind == "single":
            exp = [[clip1(preds[0][i][j]) for j in range(w)] for i in range(h)]
        elif kind == "avg":
            exp = [[clip1(im.round2(preds[0][i][j] + preds[1][i][j], 1 + post)) for j in range(w)] for i in range(h)]
        elif kind == "dist":
            wt0, wt1 = plan[1]["wt0"], plan[1]["wt1"]
            exp = [[clip1(im.round2(wt0 * preds[0][i][j] + wt1 * preds[1][i][j], 4 + post)) for j in range(w)]
                   for i in range(h)]
        else:
            exp = [[(preds[0][i][j], preds[1][i][j]) for j in range(w)] for i in range(h)]
        for k, r in enumerate(plan):
            pb = runs & 1
            label = (f"iter {it} run {k}: {kind} {w}x{h} bd {bd} interp ({r['interp_x']},{r['interp_y']}) frac ({r['fx']},{r['fy']}) "
                     f"step ({xs},{ys}) warp {use_warp}")
            # the patch of this run goes into the buffer the run before the previous one used: that run's horizontal pass
            # is over (the previous run could only start once the horizontal side was free)
            if use_warp:
                await write_patch_buf(dut, pb, r["lst"], r["ref"], refW, refH, r["x0"], r["y0"], r["rw"], r["rh"])
            else:
                await write_patch_buf(dut, pb, r["lst"], r["ref"], refW, refH, r["x0"], r["y0"], w, h, xs, ys, r["trim"])
            tag = runs & 3
            col.pending.append(dict(tag=tag, label=label, w=w, h=h, mode=r["mode"], exp=exp if k == len(plan) - 1 else None))
            await start_when_ready(dut, r["lst"], w, h, r["interp_x"], r["interp_y"], r["fx"], r["fy"], bd, r["mode"], r["wt0"], r["wt1"],
                                   xs, ys, r["warp"], pb, tag, direct=rng.choice([0, 0, 1, 2, 2]), trim=r["trim"])   # 2: direct and wide
            runs += 1
            assert not col.failures, col.failures[0]
        stats[kind] += 1
        stats["scaled"] += (xs, ys) != (1024, 1024)
        count_limits(stats, w, h, xs, ys)
        stats["warp"] += use_warp
        stats["samples"] += w * h
    waited = 0
    while col.dones < runs:
        await RisingEdge(dut.clk)
        waited += 1
        assert waited < 200000, f"{runs - col.dones} runs never finished"
    await Timer(1, "ns")
    assert not col.failures, col.failures[0]
    assert col.overlap_cycles > 0, "the two sides never overlapped"
    assert col.wide_cycles > 0 and col.two_word_cycles > 0, f"wide entries {col.wide_cycles}, two-word cycles {col.two_word_cycles}: one kind never left"
    dut._log.info(f"OK: {runs} runs back to back, {stats}; both sides busy in {col.overlap_cycles} of {col.busy_cycles} busy cycles "
                  f"({100 * col.overlap_cycles // max(col.busy_cycles, 1)}%); {col.wide_cycles} wide entries, {col.two_word_cycles} two-word cycles{trace_line(tr)}")


# ---------------------------------------------------------------------------------------------------------------
# A scaled run behind a full output FIFO (K60-292): its vertical pass must stand still wherever it is when the FIFO is full. The other tests' holds never last until it is.

@cocotb.test()
async def scaled_run_stalls(dut):
    rng = random.Random(int(os.environ.get("MC_SEED", "1")) + 292); random.seed(292)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1; dut.v_hold.value = 0; dut.out_wait.value = 0; dut.chase.value = 0
    dut.patch_we.value = 0; dut.patch_n.value = 0; dut.start.value = 0; dut.direct.value = 0; dut.wide.value = 0; dut.patch_buf.value = 0; dut.rbuf.value = 0; dut.run_tag.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    col = RunCollector(dut); cocotb.start_soon(col.run())
    scaled_clocks, open_up = [0], [False]

    async def hold():
        """No word leaves before the scaled run is in the vertical pass (the run before it fills 224 of the FIFO's entries), then a few clocks at a time, until it has been held up long enough."""
        V_RUNS = 2
        while True:
            running = int(dut.vst.value) == V_RUNS; scaled_clocks[0] += running
            shut = not open_up[0] and scaled_clocks[0] < 1500 and (running or not scaled_clocks[0])
            for on, n in ((1, rng.randint(9, 30)), (0, rng.randint(1, 5) if running else 0)) if shut else ((0, 1),):
                dut.v_hold.value = on
                for _ in range(n):
                    await RisingEdge(dut.clk); scaled_clocks[0] += int(dut.vst.value) == V_RUNS
                await Timer(1, "ns")
    cocotb.start_soon(hold())
    runs, long_ones = 0, 0
    for it in range(4):
        scaled_clocks[0] = 0
        for w, h, xs, ys in ((64, 56, 1024, 1024), (32, 32, rng.randint(512, 2048), rng.randint(512, 2047))):
            ref = reference(rng, 80, 80, 1023); fx, fy = unscaled_phases(rng) if xs == 1024 else (rng.randint(0, 1023), rng.randint(0, 1023))
            ix, iy, pb = rng.randint(0, 3), rng.randint(0, 2), runs & 1
            pred = model_pred(ref, 80, 80, 3, 3, fx, fy, xs, ys, w, h, ix, iy, 10, False)
            await write_patch_buf(dut, pb, 0, ref, 80, 80, 3, 3, w, h, xs, ys)
            col.pending.append(dict(tag=runs & 3, label=f"round {it}: {w}x{h} step ({xs},{ys}) frac ({fx},{fy}) interp ({ix},{iy})", w=w, h=h, mode=0,
                                    exp=[[min(1023, max(0, v)) for v in row] for row in pred]))
            await start_when_ready(dut, 0, w, h, ix, iy, fx, fy, 10, 0, 0, 0, xs, ys, None, pb, runs & 3)
            runs += 1
        waited = 0
        while col.dones < runs:
            await RisingEdge(dut.clk); waited += 1
            assert waited < 60000, "a run never finished"
        await Timer(1, "ns")
        assert not col.failures, col.failures[0]
        long_ones += scaled_clocks[0] > 300                     # by itself it takes 2 quads of at most 7 + 64 clocks
    assert long_ones >= 3, f"only {long_ones} of 4 scaled runs were held up"
    dut._log.info(f"OK: {runs} runs, {long_ones} scaled ones held up by a full output FIFO")


# Chasing runs (2026-11-24, K60-94): recon_top starts an unscaled run with its request, before the patch is in, and
# the horizontal pass follows ref_fetch's writer through the patch buffer. Here the writer (whole quads, as ref_fetch
# delivers them, with idle cycles between) starts some cycles before or after the run, on alternating buffers and with
# the request number counting; the outputs are the model's whichever of the two leads. With HW8 the writer delivers whole
# octets. A share MC_WARP of the runs are warp runs (strips of up to 64 x 64 with HW8=2, else one 8 x 8).
async def write_patch_chased(dut, pb, lst, seq, ref, refW, refH, x0, y0, w, h, rng, lead, gap, trim=0):
    rows, words = patch_extent(w, h, 1024, 1024)
    xb = x0 - 3
    if trim & 1:
        words, xb = (w + 3) >> 2, x0
    def word(srow, w4):
        v = 0
        for l in range(4):
            v |= srow[im.clip3(0, refW - 1, xb + 4 * w4 + l)] << (PW * l)
        return v
    for _ in range(lead):
        await RisingEdge(dut.clk)
    await Timer(1, "ns")
    for r in (range(3, h + 3) if trim & 2 else range(rows)):
        srow = ref[im.clip3(0, refH - 1, y0 - 3 + r)]
        for w4 in range(0, words, NWC):
            while rng.random() < gap:                     # the writer waits for a row (its data, the ring)
                dut.patch_we.value = 0
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
            n = min(NWC, words - w4)
            dq = rng.getrandbits(4 * PW * NWC) & ~((1 << (4 * PW * n)) - 1)
            for j in range(n):
                dq |= word(srow, w4 + j) << (4 * PW * j)
            dut.patch_we.value = 1; dut.patch_buf.value = pb; dut.patch_list.value = lst; dut.patch_seq.value = seq
            dut.patch_row.value = r; dut.patch_w4.value = w4; dut.patch_n.value = n - 1; dut.patch_dq.value = dq
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
    dut.patch_we.value = 0; dut.patch_n.value = 0


@cocotb.test()
async def mc_filt_chase(dut):
    iters = int(os.environ.get("MC_CHASE_ITERS", "120"))
    rng = random.Random(int(os.environ.get("MC_SEED", "1")) + 77)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1
    dut.patch_we.value = 0; dut.patch_n.value = 0; dut.start.value = 0; dut.direct.value = 0; dut.wide.value = 0; dut.run_tag.value = 0
    dut.chase.value = 0; dut.run_seq.value = 0; dut.patch_seq.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    seq, pb = 5, 0
    stats = {"runs": 0, "run_first": 0, "writer_first": 0, "warp": 0, "samples": 0}
    cocotb.start_soon(random_hold(dut, int(os.environ.get("MC_SEED", "1")) + 8, dut.out_valid)); cocotb.start_soon(watch(dut))
    tr = port_trace(dut)
    warp_share = float(os.environ.get("MC_WARP", "0.3"))
    for it in range(iters):
        bd = rng.choice([8, 10, 10])
        mx = (1 << bd) - 1
        w, h = rng.choice(SIZES), rng.choice(SIZES)
        refW, refH = rng.randint(8, 80), rng.randint(8, 80)
        ref = reference(rng, refW, refH, mx)
        x0 = rng.randint(-12, refW + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refW - w))
        y0 = rng.randint(-12, refH + 4) if rng.random() < 0.5 else rng.randint(0, max(0, refH - h))
        fx, fy = unscaled_phases(rng)
        interp_x, interp_y = rng.randint(0, 3), rng.randint(0, 3)
        warp = None
        trim = pick_trim(rng, fx, fy)
        if rng.random() < warp_share:
            trim = 0
            w, h = warp_size(rng)
            ws = warp_strip(rng, ref, refW, refH, w, h, bd, False)
            x0, y0, warp, exp = ws["x0"], ws["y0"], ws["warp"], ws["pred"]
        else:
            exp = model_pred(ref, refW, refH, x0, y0, fx, fy, 1024, 1024, w, h, interp_x, interp_y, bd, False)
        # who leads: the run by up to 40 cycles (it stalls on the first quad), or the writer by up to a whole patch
        run_first = rng.random() < 0.5
        lead = rng.randint(1, 40) if run_first else 0
        wait = 0 if run_first else rng.choice([0, 1, 2, 3, rng.randint(4, 500)])
        gap = rng.choice([0.0, 0.0, 0.2, 0.6])
        if warp and rng.random() < 0.4:
            gap = 0.9            # a row takes the writer longer than an 8 x 8 takes the run: one across column 32 finds only the row's first octet written
        wtask = cocotb.start_soon(write_patch_chased(dut, pb, 0, seq, ref, refW, refH, x0, y0, ws["rw"] if warp else w, ws["rh"] if warp else h, rng, lead, gap, trim))
        for _ in range(wait):
            await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.rbuf.value = pb; dut.chase.value = 1; dut.run_seq.value = seq
        got, n, cycles = await run(dut, 0, w, h, interp_x, interp_y, fx, fy, bd, 0, 0, 0, warp=warp, trim=trim)
        await wtask
        clip1 = lambda v: 0 if v < 0 else mx if v > mx else v  # noqa: E731
        assert n == w * h, f"chase iter {it}: got {n} samples, expected {w * h} ({w}x{h})"
        for i in range(h):
            for j in range(w):
                assert got[i][j] == clip1(exp[i][j]), (f"chase iter {it}: {w}x{h} bd {bd} warp {warp is not None} trim {trim} run_first {run_first} lead {lead} wait {wait} gap {gap} "
                                                       f"seq {seq} buf {pb}: ({j},{i}) rtl {got[i][j]} model {clip1(exp[i][j])}")
        stats["runs"] += 1; stats["run_first"] += run_first; stats["writer_first"] += not run_first; stats["samples"] += w * h
        stats["warp"] += warp is not None
        seq = (seq + 1) & 7; pb ^= 1
    dut.chase.value = 0
    if STRIPS and iters >= 100 and warp_share >= 0.3:
        assert all(WARP_STATS.values()), f"a kind of warp strip never ran: {WARP_STATS}"
    assert os.environ.get("MC_NOTRIM") or all(TRIM_RUNS), f"a kind of trim never ran: {TRIM_RUNS}"
    dut._log.info(f"OK chase: {stats}; runs by trim (none, x, y, both) so far {TRIM_RUNS}; warp {WARP_STATS}{trace_line(tr)}")
