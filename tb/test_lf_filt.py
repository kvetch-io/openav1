"""Fuzz the deblocking sample filter (rtl/lf_filt.sv, combinational) against lf_model.LoopFilter.sample_filter on one
line of 14 samples: random bit depth, plane kind, filter size and strength; the samples are drawn so that every filter
(none, narrow with and without hev, 6-tap, 8-tap, 14-tap) fires often. The line after the model's filter must equal the
RTL's out where mod is set and the input elsewhere (out must also repeat the input where mod is clear), and mod must name exactly the
positions of the filter the model took. Half of the lines are aimed: samples at the ends of the range, steps beside a power of two,
differences on or beside the thresholds or one bit away from them, steps of about blimit across the edge. Each of the
six outcomes (none, narrow with and without hev, chroma 6-tap, luma 8-tap, luma 14-tap) must occur at least 200 times.
Env: LFF_ITERS (default 30000), LFF_SEED, LFF_PIPE=1 (the two-stage build, PIPE = 1: see the scrambling below)."""
import os
import random
import types
import cocotb
from px import PMASK, PW
from cocotb.triggers import Timer

import lf_model as lfm


@cocotb.test()
async def lf_filt_vs_model(dut):
    iters = int(os.environ.get("LFF_ITERS", "30000"))
    rng = random.Random(int(os.environ.get("LFF_SEED", "1")))
    kinds = {}
    pipe = os.environ.get("LFF_PIPE", "0") == "1"
    chroma_only = os.environ.get("LF_CHROMA_ONLY", "0") == "1"      # the LUMA = 0 build: chroma lines only
    dut.clk.value = 0; dut.ce.value = 0
    for it in range(iters):
        bd = rng.choice([8, 10, 10])
        mx = (1 << bd) - 1
        chroma = True if chroma_only else rng.random() < 0.35
        fsize = rng.choice([4, 8]) if chroma else rng.choice([4, 8, 16])
        lvl = rng.randint(1, 63)
        sharp = rng.choice([0, 0, 3, 7])
        shift = 2 if sharp > 4 else 1 if sharp > 0 else 0
        limit = max(1, min(9 - sharp, lvl >> shift)) if sharp > 0 else max(1, lvl >> shift)
        blimit = 2 * (lvl + 2) + limit
        thresh = lvl >> 4
        # samples: a base level per side with small or large steps, so flat, edge and busy lines all occur
        style = rng.random()
        step = (1 << (bd - 8))
        base_p = rng.randint(0, mx); base_q = max(0, min(mx, base_p + rng.choice([0, 1, 2, 4, 8, 20, 60]) * step * rng.choice([-1, 1])))
        noise = 0 if style < 0.35 else step if style < 0.7 else rng.choice([2, 4, 16, 64]) * step
        line = [max(0, min(mx, (base_p if i < 7 else base_q) + rng.randint(-noise, noise))) for i in range(14)]
        if rng.random() < 0.1:
            line = [rng.randint(0, mx) for _ in range(14)]
        aim = rng.random()
        if aim < 0.12:                                       # the narrow filter where its clamps bind: both sides near the same end, or at both ends
            e = rng.choice([0, mx]); lvl = 63; limit = 63; blimit = 193; thresh = rng.randint(0, 3)
            line = [abs(e - rng.choice([0, 0, 1, 2, 3, rng.randint(0, 40 * step)])) for _ in range(14)]
        elif aim < 0.24:                                     # around a power of two: long carries, every bit of a difference changes
            c = 1 << rng.randrange(3, bd); d = rng.choice([1, 1, 2, 4]) * step
            line = [max(0, min(mx, c + rng.randint(-d, d))) for _ in range(14)]
        elif aim < 0.36:                                     # flat but for one or two samples, which are a threshold away or one more
            c = rng.randint(0, mx); line = [c] * 14
            for _ in range(rng.choice([1, 1, 2])):
                t = rng.choice([step, step, limit * step, thresh * step, 1 << rng.randrange(bd)]) + rng.choice([-1, 0, 0, 1])
                if rng.random() < 0.4:                       # a threshold and one bit more: every bit of the comparison decides alone
                    t = rng.choice([step, step, limit * step, thresh * step]) ^ (1 << rng.randrange(bd))
                line[rng.randrange(14)] = max(0, min(mx, c + rng.choice([-1, 1]) * t))
        elif aim < 0.46:                                     # one sample off a flat line by the flatness threshold and one bit more
            c = rng.randint(0, mx); line = [c] * 14; fsize = 8 if chroma else 16; lvl = 63; limit = 63; blimit = 193
            line[rng.randrange(14)] = max(0, min(mx, c + rng.choice([-1, 1]) * (step ^ (1 << rng.randrange(bd)))))
        elif aim < 0.54:                                     # a step across the edge of about blimit (2 |p0 - q0| + |p1 - q1| / 2)
            c = rng.randint(0, mx); d = int(blimit * step / 2.5 * rng.uniform(0.4, 1.1)) * rng.choice([-1, 1])
            line = [c] * 7 + [max(0, min(mx, c + d))] * 7
        dut.bit_depth.value = bd; dut.chroma.value = int(chroma); dut.filter_size.value = fsize
        dut.limit.value = limit; dut.blimit.value = blimit; dut.thresh.value = thresh
        dut.pix.value = sum(v << (PW * i) for i, v in enumerate(line))
        await Timer(1, "ns")
        if pipe:                                             # two-stage build: clock the decision stage in, then
            dut.ce.value = 1; dut.clk.value = 1              # scramble the inputs (ce low): the outputs must come from
            await Timer(1, "ns")                             # the stage's registers alone
            dut.clk.value = 0; dut.ce.value = 0
            dut.pix.value = rng.getrandbits(14 * PW); dut.filter_size.value = rng.choice([4, 8, 16])
            dut.limit.value = rng.randint(1, 63); dut.blimit.value = rng.randint(1, 193); dut.thresh.value = rng.randint(0, 3)
            await Timer(1, "ns")
            for _ in range(rng.randrange(3)):                # an edge without ce changes nothing. None, one or two of them: a stage that
                dut.clk.value = 1                            # turned a bit round at every edge would be right after each second one
                await Timer(1, "ns")
                dut.clk.value = 0
                await Timer(1, "ns")
        out = int(dut.out.value); mod = int(dut.mod.value)
        got = list(line)
        for k in range(-6, 6):
            if (mod >> (k + 6)) & 1:
                got[7 + k] = (out >> (PW * (k + 6))) & PMASK
            else:
                assert ((out >> (PW * (k + 6))) & PMASK) == line[7 + k], f"iter {it}: out at an unmodified position {k} differs from the input"
        plane = 1 if chroma else 0
        m = lfm.LoopFilter(types.SimpleNamespace(BitDepth=bd), None, [[list(line)], [list(line)], [list(line)]])
        took = []                                            # which filter the model applied
        nar, wid = m.narrow, m.wide
        m.narrow = lambda hev, *a: (took.append("narrow_hev" if hev else "narrow"), nar(hev, *a))[1]
        m.wide = lambda x, y, pl, dx, dy, lg: (took.append(("chroma6" if pl else "luma8") if lg == 3 else "luma14"), wid(x, y, pl, dx, dy, lg))[1]
        m.sample_filter(7, 0, plane, limit, blimit, thresh, 1, 0, fsize)
        exp = m.planes[plane][0]
        assert got == exp, (f"iter {it}: bd {bd} chroma {chroma} size {fsize} limit {limit} blimit {blimit} thresh {thresh}\n"
                            f"  in  {line}\n  rtl {got}\n  exp {exp}\n  mod {mod:012b} model took {took}")
        kind = took[0] if took else "none"
        kinds[kind] = kinds.get(kind, 0) + 1
        want = {"none": 0, "narrow": 0x0F0, "narrow_hev": 0x060, "chroma6": 0x0F0, "luma8": 0x1F8, "luma14": 0xFFF}[kind]
        assert mod == want, f"iter {it}: mod {mod:012b}, the model's filter {kind} changes {want:012b}"
    need = ["none", "narrow", "narrow_hev", "chroma6"] + ([] if chroma_only else ["luma8", "luma14"])
    assert all(kinds.get(k, 0) > 200 for k in need), kinds
    dut._log.info(f"OK: {kinds}")
