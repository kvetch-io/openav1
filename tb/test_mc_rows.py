"""The vertical pass of scaled runs in rtl/mc_filt.sv: each strip row is read once and kept for the output rows after it (K60-300).

Runs back to back against tb/recon_model.py, every list with steps of its own, over the cases where rows could be kept wrongly: none, one or two
rows read between two output rows, up to sixteen output rows from one window, first and last phases, neighbouring groups and runs of opposite
full scale, unscaled, trimmed and warped runs before and after, two of three runs with words held back. Beside the samples, the clocks
of every run in the vertical pass. Scaled down the column: for each group the rows down to the first output row's last one, then one clock an output row, two
where it moves on by two rows. Scaled across only, or not at all: a strip row a clock for four groups.
Counted at the vertical pass and wanted in the last line (OK_NEED): the output rows by rows read before them, clocks that stood still by what they
would have done, parked words used in a clock without a row read.
Env: MR_ITERS (default 1), MR_SEED. tools/mc_rows_faults.sh plants mistakes that must fail here."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

import intra_model as im
import test_mc_filt as MF

V_RUNS = 2
V_RUN4 = 4
STEPS = [64, 100, 511, 512, 683, 1000, 1023, 1024, 1025, 1152, 1365, 1536, 2047, 2048]


def plane(rng, mx):
    """A reference of 80 x 80: noise, a full-scale checkerboard, or bands of 4 to 9 columns and rows of opposite full scale."""
    k = rng.randrange(4)
    if k == 0:
        return [[rng.randint(0, mx) for _ in range(80)] for _ in range(80)]
    if k == 1:
        return [[mx * ((x ^ y) & 1) for x in range(80)] for y in range(80)]
    a, b = rng.randint(4, 9), rng.randint(1, 9)
    return [[mx * ((x // a + (y // b if k == 3 else 0)) & 1) for x in range(80)] for y in range(80)]


def quad_clocks(w, h, trim):
    return (w + 15) // 16 * (h if trim & 2 else h + 7)


def pass_clocks(yf, ys, h):
    ends = [(yf + ys * i >> 10) + 7 for i in range(h)]
    return ends[0] + 1 + sum(max(1, b - a) for a, b in zip(ends, ends[1:]))


class Watch:
    """What the vertical pass does in each clock of a scaled run, and how many clocks each run takes."""

    def __init__(self, dut):
        self.dut, self.want, self.bad = dut, [], []
        self.n = dict(rows0=0, rows1=0, rows2=0, one_window=0, still_both=0, still_read=0, still_row=0, still_long=0, parked_no_read=0)
        self.runs = 0

    async def go(self):
        d, clocks, reads, same, still = self.dut, 0, 0, 0, 0
        first, was, last = True, 0, 0
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            vst = int(d.vst.value)
            if vst not in (V_RUNS, V_RUN4) or clocks and vst != was:
                if clocks and last:                               # (a warp strip comes in 8 x 8s, with or without a pause between them)
                    w = self.want.pop(0) if self.want else ("none", 0)
                    if w[1] is not None and w != (was, clocks):
                        self.bad.append(f"run {self.runs}: {clocks} clocks in state {was} of the vertical pass, not {w[1]} in {w[0]}")
                    self.runs += 1
                clocks, first, reads, same = 0, True, 0, 0
                if vst not in (V_RUNS, V_RUN4):
                    continue
            was, last = vst, int(d.v_lastb.value) or vst == V_RUNS
            if vst == V_RUN4:
                clocks += not int(d.f_stall.value)
                continue
            rd, c = int(d.vs_rd.value), int(d.vs_c.value)
            if int(d.f_stall.value):
                still += 1
                self.n["still_both" if rd and c else "still_read" if rd else "still_row"] += 1
                self.n["still_long"] += still == 4
                continue
            still = 0
            clocks += 1
            reads += rd
            if c:
                if first:
                    same = 0
                else:
                    self.n[f"rows{min(reads, 2)}"] += 1
                    same = same + 1 if reads == 0 else 0
                    self.n["one_window"] = max(self.n["one_window"], same + 1)
                self.n["parked_no_read"] += not rd and int(d.v_mode.value) >= 2
                reads = 0
                first = int(d.vi.value) == int(d.v_h.value) - 1


@cocotb.test()
async def mc_rows(dut):
    rng = random.Random(int(os.environ.get("MR_SEED", "1"))); random.seed(rng.random())
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1; dut.v_hold.value = 0; dut.out_wait.value = 0; dut.chase.value = 0
    for s in ("patch_we", "patch_n", "start", "direct", "wide", "patch_buf", "rbuf", "run_tag"):
        getattr(dut, s).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    col, watch = MF.RunCollector(dut), Watch(dut)
    cocotb.start_soon(col.run()); cocotb.start_soon(watch.go()); cocotb.start_soon(MF.watch(dut))
    holding = [False]

    async def hold():
        """Words held back for long enough that the FIFO fills (240 entries), then let out a few at a time."""
        r = random.Random(5)
        while True:
            on = holding[0] and r.random() < 0.75
            dut.v_hold.value = int(on)
            for _ in range(r.randint(20, 90) if on else r.randint(1, 30)):
                await RisingEdge(dut.clk)
            await Timer(1, "ns")
    cocotb.start_soon(hold())

    cases = [(ys, yf) for ys in STEPS for yf in (0, 1023, None)] * int(os.environ.get("MR_ITERS", "1"))
    rng.shuffle(cases)
    runs, st = 0, dict(scaled=0, across_only=0, unscaled=0, trimmed=0, warp=0, parked=0, **dict.fromkeys(MF.LIMITS, 0))

    async def play(lists, w, h, bd, kind):
        nonlocal runs
        mx = (1 << bd) - 1
        clip = lambda v: min(mx, max(0, v))                   # noqa: E731
        preds, plan = [], []
        for k, (xs, ys, xf, yf, trim) in enumerate(lists):
            ref, x0, y0 = plane(rng, mx), rng.randint(-6, 20), rng.randint(-6, 20)
            ix, iy = rng.randint(0, 3), rng.randint(0, 3)
            preds.append(MF.model_pred(ref, 80, 80, x0, y0, xf, yf, xs, ys, w, h, ix, iy, bd, len(lists) > 1))
            plan.append((ref, x0, y0, ix, iy))
        wt = rng.choice(MF.T.Quant_Dist_Lookup)
        rows = [(i, j) for i in range(h) for j in range(w)]
        exp = [[0] * w for _ in range(h)]
        for i, j in rows:
            p = [q[i][j] for q in preds]
            exp[i][j] = clip(p[0]) if kind == 0 else clip(im.round2(p[0] + p[1], 5)) if kind == 2 else clip(im.round2(wt[0] * p[0] + wt[1] * p[1], 8)) if kind == 3 else tuple(p)
        for k, ((xs, ys, xf, yf, trim), (ref, x0, y0, ix, iy)) in enumerate(zip(lists, plan)):
            mode, last = (kind, True) if k == len(lists) - 1 else (1, False)
            scaled = (xs, ys) != (1024, 1024)
            watch.want.append((V_RUNS, (w + 15) // 16 * pass_clocks(yf, ys, h)) if ys != 1024 else (V_RUN4, quad_clocks(w, h, trim)))
            st["scaled"] += scaled; st["across_only"] += scaled and ys == 1024; st["unscaled"] += not scaled; st["trimmed"] += bool(trim & 2); st["parked"] += k == 1; MF.count_limits(st, w, h, xs, ys)
            await MF.write_patch_buf(dut, runs & 1, k, ref, 80, 80, x0, y0, w, h, xs, ys, trim)
            col.pending.append(dict(tag=runs & 3, label=f"run {runs}: list {k} kind {kind} {w}x{h} bd {bd} steps ({xs},{ys}) frac ({xf},{yf}) interp ({ix},{iy}) trim {trim}",
                                    w=w, h=h, mode=mode, exp=exp if last else None))
            await MF.start_when_ready(dut, k, w, h, ix, iy, xf, yf, bd, mode, wt[0], wt[1], xs, ys, None, runs & 1, runs & 3,
                                      direct=rng.choice([0, 1, 2]), trim=trim)
            runs += 1
            assert not col.failures, col.failures[0]
            assert not watch.bad, watch.bad[0]

    async def warped(bd):
        nonlocal runs
        mx, (w, h) = (1 << bd) - 1, MF.warp_size(rng)
        ref = plane(rng, mx)
        ws = MF.warp_strip(rng, ref, 80, 80, w, h, bd, False)
        await MF.write_patch_buf(dut, runs & 1, 0, ref, 80, 80, ws["x0"], ws["y0"], ws["rw"], ws["rh"])
        col.pending.append(dict(tag=runs & 3, label=f"run {runs}: warp {w}x{h}", w=w, h=h, mode=0, exp=[[min(mx, max(0, v)) for v in r] for r in ws["pred"]]))
        await MF.start_when_ready(dut, 0, w, h, 0, 0, 0, 0, bd, 0, 0, 0, 1024, 1024, ws["warp"], runs & 1, runs & 3)
        watch.want.append((V_RUN4, None))
        runs += 1; st["warp"] += 1

    def unscaled(h):
        fx, fy = MF.unscaled_phases(rng)
        return (1024, 1024, fx, fy, MF.pick_trim(rng, fx, fy))

    for n, (ys, yf) in enumerate(cases):
        holding[0] = n % 3 != 0
        bd = rng.choice([8, 10])
        for w, h in ((2, 2), (rng.choice([4, 8, 16]), rng.choice([2, 4, 8, 16, 32])), (32, 32)):
            if holding[0] and w == 32 == h:              # 224 of the FIFO's entries: it fills while the scaled run after it is in the vertical pass
                await play([unscaled(56)], 64, 56, bd, 0)
            xs = rng.choice([1024 + 128, 1536, 2048, 2048 - 1, 512]) if ys == 1024 else rng.choice([1024, *STEPS])
            first = (xs, ys, rng.choice([0, 1023, rng.randint(0, 1023)]), rng.randint(0, 1023) if yf is None else yf, 0)
            kind = rng.choice([0, 0, 2, 3, 4])
            lists = [first]
            if kind:
                yo = rng.choice(STEPS)
                other = unscaled(h) if rng.random() < 0.3 else (rng.choice(STEPS[:-1]) if yo != 1024 else 1365, yo, rng.randint(0, 1023), rng.randint(0, 1023), 0)
                lists = [first, other] if rng.random() < 0.5 else [other, first]
            await play(lists, w, h, bd, kind)
            if rng.random() < 0.3:
                await play([unscaled(h)], *rng.choice([(64, 64), (16, 16), (8, 4), (4, 2)]), bd, 0)
            if rng.random() < 0.1:
                await warped(bd)
    holding[0] = False
    waited = 0
    while col.dones < runs:
        await RisingEdge(dut.clk); waited += 1
        assert waited < 60000, f"{runs - col.dones} runs never finished"
    await Timer(1, "ns")
    assert not col.failures, col.failures[0]
    assert not watch.bad, watch.bad[0]
    assert not watch.want, f"{len(watch.want)} runs never came to the vertical pass"
    dut._log.info(f"OK: {dict(runs=runs, clocked=watch.runs, **st, **watch.n)}")
