"""rtl/sr_stream.sv (super-resolution for the streaming filter chain: line segments upscaled horizontally, column by
column) against superres_model.upscale_row. Bands of made-up lines: any upscaled width, every denominator 9..16, 8 /
10 bit, segments of 8 (luma, 4:4:4 chroma) and of 4 (subsampled chroma), 1 to 150 lines a column, the input with
gaps and the output held back at random; every line of every output column must come once, in order, with its tag and
its last flag, and equal the model inside the upscaled picture. A share of the bands runs with use_sr = 0 (wires).
busy is compared in every clock: high from a band's first line to its last output, low before, after and in a frame
without super-resolution (fc_plane ends a band by it). Before some bands comes one that brings no line, as the boundary
lines' upscaler gets them. In a plane of 4-sample segments the upper half of a line that comes out is 0.
Before all that, the step and the first position (step_x, init_subpel) of SR_GEOM pictures of 16 to 4,096 samples, without a line.
Every 20th band is a picture of 2,100 to 4,096 samples, the first of them luma at denominator 9: only a step near 1 reads
the window's sample 21 with a tap that is not 0. Every 7th band is a small picture that reads the furthest sample from one of the
window's eight places (corner). SR_WIDE=<n>: every picture about n samples wide.
SR_BAD_TAG=1: in a band's last column the last line has another tag than before, which the stage's own check must stop (tools/sr_stream_faults.sh).
Env: SR_SEED, SR_BANDS (default 60), SR_WIDE, SR_GEOM (default 600; all: every pair of widths, 37,552)."""
import os
import random
import types
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

import superres_model as srm


def widths():
    """Every (upscaled width, denominator, subsampled) with a (decoded, upscaled) plane width of its own, pictures of 16 to 4,096 samples"""
    seen = {}
    for UW in range(16, 4097):
        for d in range(9, 17):
            FW = (UW * 8 + d // 2) // d
            for s in (0, 1):
                seen.setdefault(((FW + s) >> s, (UW + s) >> s), (UW, d, s))
    return list(seen.values())


def corner(o):
    """The narrowest luma picture with a column that starts at sample o of the window and whose last sample's last tap, not 0, is the
    window's furthest, 14 samples on: about one column in a hundred (K60-292)"""
    for UW in range(16, 4097):
        for d in (9, 10):
            FW = (UW * 8 + d // 2) // d
            hdr = types.SimpleNamespace(FrameWidth=FW, UpscaledWidth=UW, FrameHeight=64, subsampling_x=0, subsampling_y=0, MiCols=2 * ((FW + 7) >> 3))
            _, _, step, first, max_x = srm._plane_params(hdr, 0)
            for x in range(0, UW - 7, 8):
                a = -(1 << 14) + first + x * step; b = a + 7 * step
                lo = max((a >> 14) - 3, 0)
                if lo % 8 == o and min((b >> 14) + 4, max_x) - lo == 14 and srm.T.Upscale_Filter[(b & 16383) >> 8][7]:
                    return UW, d
    raise AssertionError(f"no picture reads the window's sample {o + 14}")


@cocotb.test()
async def sr_stream_vs_model(dut):
    rng = random.Random(int(os.environ.get("SR_SEED", "1")))
    bands = int(os.environ.get("SR_BANDS", "60")); wide = os.environ.get("SR_WIDE"); bad_tag = os.environ.get("SR_BAD_TAG") == "1"
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("bit_depth", "use_sr", "ssx", "down_w", "up_w", "max_x", "band_start", "n_seg_in", "in_valid", "in_line", "in_tag", "in_last", "out_ready"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk); await Timer(1, "ns")
    stats = dict(geometries=0, corners=0, slow=0, busy=0, empty=0, wide=0, bands=0, bypass=0, lines_in=0, lines_out=0, samples=0, denoms=set(), stalls=0, max_ratio=0.0)
    got = []
    stall = [0.0]
    band = dict(sr=False, taken=0, lines=0)                  # super-resolution on, lines taken so far, lines to come out in all

    async def taker():
        while True:
            await RisingEdge(dut.clk)
            await Timer(1, "ns")                             # the taker is ready at random
            r = 0 if rng.random() < stall[0] else 1
            dut.out_ready.value = r; stats["stalls"] += 1 - r
            await Timer(3, "ns")                             # after the sender has put its line (2 ns after the edge)
            want = int(band["sr"] and band["taken"] > 0 and len(got) < band["lines"])
            if want:
                assert int(dut.busy.value) == 1, f"band {stats['bands']}: busy is low, {band['taken']} lines taken, {len(got)} of {band['lines']} out"
                stats["busy"] += 1
            elif not band["sr"] or not band["taken"]:
                assert int(dut.busy.value) == 0, f"band {stats['bands']}: busy is high without a line (use_sr {band['sr']})"
            # out_valid and out_ready as the next clock edge will see them: that edge takes the line
            if int(dut.out_valid.value) and r:
                got.append((int(dut.out_line.value), int(dut.out_tag.value), int(dut.out_last.value)))
    cocotb.start_soon(taker())
    geom = os.environ.get("SR_GEOM", "600")
    geom = widths() if geom == "all" else [(rng.choice([rng.randint(16, 4096), rng.randint(16, 300), 4096 - rng.randint(0, 15), 3840]), 9 + (i >> 1) % 8, i & 1)
                                           for i in range(int(geom))]
    for UW, denom, ssx in geom:                              # what the two divisions give, for more widths than bands can have
        FW = (UW * 8 + denom // 2) // denom
        hdr = types.SimpleNamespace(FrameWidth=FW, UpscaledWidth=UW, FrameHeight=64, subsampling_x=ssx, subsampling_y=0, MiCols=2 * ((FW + 7) >> 3))
        up_w, _, step, first, max_x = srm._plane_params(hdr, ssx)
        dut.use_sr.value = 1; dut.ssx.value = ssx; dut.down_w.value = (FW + ssx) >> ssx; dut.up_w.value = up_w
        dut.max_x.value = max_x; dut.n_seg_in.value = (max_x + 1) >> (2 if ssx else 3)
        band["sr"] = True; dut.band_start.value = 1
        await RisingEdge(dut.clk); await Timer(2, "ns")
        dut.band_start.value = 0
        await ClockCycles(dut.clk, 67); await Timer(2, "ns")
        g = (int(dut.step_x.value), int(dut.init_subpel.value))
        assert g == (step, first), f"width {(FW + ssx) >> ssx} -> {up_w} (denom {denom}): step, first position {g}, model {(step, first)}"
        # no sample of the picture has one of its first four taps right of the last decoded sample (what the clamp at max_x does there is
        # never seen in a picture)
        assert (-(1 << 14) + first + (up_w - 1) * step) >> 14 <= max_x
        stats["geometries"] += 1
    corners = [corner(o) for o in range(8)]
    for b in range(bands):
        ssx = rng.random() < 0.4
        use_sr = rng.random() >= 0.12
        bd = rng.choice([8, 10, 10]); mx = (1 << bd) - 1
        big = bool(wide) or b % 20 == 19
        if big and not wide:
            use_sr = True; ssx = b % 40 == 39
        far = not big and b % 7 == 3
        if far:
            use_sr = True; ssx = False; stats["corners"] += 1
        denom = 9 + ((b // 20 if big and not wide else b) % 8) if use_sr else 8
        UW = rng.choice([rng.randint(16, 64), rng.randint(65, 320), rng.choice([64, 128, 200, 256])])
        if big and not wide:
            UW = rng.randint(2100, 4096); stats["wide"] += 1
        if wide:
            UW = int(wide) - (0 if rng.random() < 0.5 else rng.randint(0, 200))
        if far:
            UW, denom = corners[b // 7 % 8]
        FW = (UW * 8 + denom // 2) // denom
        hdr = types.SimpleNamespace(FrameWidth=FW, UpscaledWidth=UW, FrameHeight=4096, subsampling_x=int(ssx), subsampling_y=0,
                                    MiCols=2 * ((FW + 7) >> 3), BitDepth=bd, use_superres=int(use_sr))
        plane = 1 if ssx else 0
        segw = 4 if ssx else 8
        cw_in = (hdr.MiCols >> ssx) * 4                       # decoded sample columns of the plane
        nseg_in = cw_in // segw
        down_w = (FW + ssx) >> ssx; up_w = (UW + ssx) >> ssx
        nl = rng.choice([1, 2, 4, 8, rng.randint(3, 40), rng.randint(41, 150)]) if not big else rng.randint(3, 4)
        if far:
            nl = 60
        kind = rng.random()
        lines = [[(rng.choice([0, mx]) if kind < 0.15 else rng.randint(0, mx)) for _ in range(cw_in)] for _ in range(nl)]
        tags = [rng.getrandbits(9) for _ in range(nl)]
        dut.bit_depth.value = bd; dut.use_sr.value = int(use_sr); dut.ssx.value = int(ssx)
        dut.down_w.value = down_w; dut.up_w.value = up_w; dut.max_x.value = cw_in - 1; dut.n_seg_in.value = nseg_in
        del got[:]
        stall[0] = rng.choice([0.0, 0.0, 0.3, 0.7])
        nseg_out = ((up_w + segw - 1) // segw) if use_sr else nseg_in
        band.update(sr=use_sr, taken=0, lines=nseg_out * nl)
        if use_sr and rng.random() < 0.2:                     # a band without a line: ready, idle, and nothing comes out
            dut.band_start.value = 1
            await RisingEdge(dut.clk); await Timer(2, "ns")
            dut.band_start.value = 0
            await ClockCycles(dut.clk, rng.choice([1, 20, 66, 90])); await Timer(2, "ns")
            assert int(dut.in_ready.value) == 1 and not got, f"band {b}: a band without a line: in_ready {dut.in_ready.value}, {len(got)} lines out"
            stats["empty"] += 1
        dut.band_start.value = 1
        await RisingEdge(dut.clk); await Timer(2, "ns")
        dut.band_start.value = 0
        gap = 0.85 if b % 10 == 6 else rng.choice([0.0, 0.0, 0.4])      # 0.85: slower than any rate, every column has to wait for its input
        if gap > 0.8:
            nl = min(nl, 24); lines = lines[:nl]; band["lines"] = nseg_out * nl; stats["slow"] += 1
        for c in range(nseg_in):
            for j in range(nl):
                while rng.random() < gap:
                    dut.in_valid.value = 0
                    await RisingEdge(dut.clk); await Timer(2, "ns")
                dut.in_valid.value = 1
                dut.in_line.value = sum(lines[j][c * segw + i] << (PW * i) for i in range(segw)) | (rng.getrandbits(4 * PW) << 4 * PW if ssx else 0)
                dut.in_tag.value = tags[j] ^ int(bad_tag and use_sr and c == nseg_in - 1 > 0 and j == nl - 1); dut.in_last.value = int(j == nl - 1)
                n = 0
                while True:
                    await ReadOnly()
                    rdy = int(dut.in_ready.value)
                    await RisingEdge(dut.clk); await Timer(2, "ns")
                    if rdy:
                        band["taken"] += 1
                        break
                    n += 1
                    assert n < 100000, f"band {b}: the stage stopped taking lines at column {c} line {j}"
        dut.in_valid.value = 0
        if use_sr:
            exp_rows = [srm.upscale_row(hdr, plane, j, lines[j]) for j in range(nl)]
            w_out = up_w
        else:
            exp_rows = lines; w_out = cw_in
        n = 0
        while len(got) < nseg_out * nl:
            await RisingEdge(dut.clk); n += 1
            assert n < 400000, f"band {b}: {len(got)} of {nseg_out * nl} lines came out (use_sr {use_sr} ssx {ssx} {down_w} -> {up_w}, {nl} lines)"
        await ClockCycles(dut.clk, 12); await Timer(2, "ns")
        assert len(got) == nseg_out * nl, f"band {b}: {len(got)} lines came out, {nseg_out * nl} expected"
        assert int(dut.n_seg_out.value) == nseg_out
        assert int(dut.busy.value) == 0 and not (use_sr and int(dut.in_ready.value)), f"band {b}: not idle 12 clocks after the last line: busy {dut.busy.value}, in_ready {dut.in_ready.value}"
        tag = f"band {b} ({'sr' if use_sr else 'wires'} ssx {int(ssx)} bd{bd} denom {denom} {down_w} -> {up_w}, {nl} lines)"
        for i, (v, t, last) in enumerate(got):
            c, j = divmod(i, nl)
            assert t == tags[j] and last == int(j == nl - 1), f"{tag}: output {i} has tag {t} last {last}, expected line {j} (tag {tags[j]})"
            assert not (use_sr and ssx) or v >> (4 * PW) == 0, f"{tag}: column {c} line {j}: the upper half of a 4-sample segment is {v >> (4 * PW):x}"
            for k in range(segw):
                x = c * segw + k
                if x >= w_out:
                    continue
                g = (v >> (PW * k)) & PMASK
                assert g == exp_rows[j][x], f"{tag}: column {c} line {j} sample {x} = {g}, model {exp_rows[j][x]}"
                stats["samples"] += 1
        stats["bands"] += 1; stats["bypass"] += not use_sr; stats["lines_in"] += nseg_in * nl; stats["lines_out"] += len(got)
        if use_sr:
            stats["denoms"].add(denom); stats["max_ratio"] = max(stats["max_ratio"], round(up_w / down_w, 3))
    stats["denoms"] = sorted(stats["denoms"])
    assert stats["denoms"] == list(range(9, 17)) and stats["bypass"] > 0 and stats["stalls"] > 1000, stats
    dut._log.info(f"OK: {stats}")
