"""Fuzz the intra predictor RTL against tb/intra_model.py.

Random edges, all modes (incl. filter-intra), all angle deltas, block sizes 4..64 (aspect <= 4:1),
8/10-bit, random availability and edge-filter settings. Env: IPRED_ITERS (default 300), IPRED_SEED, IP_LANES
(the build's NL, 4 or 8: tb/runner.py passes it as the parameter).

Every block is also held to its clocks: the R_IP_W rule of tools/recon_whatif.py (ip_w_clocks) with the rules of
tools/recon_candidates/ip/built_ip<NL>_fi.json, and every group to its place in the run of 16 samples (out_be16 exactly
the group's samples from 4 run_off + (x & 15)). The above row is written in groups of four (edge_we4, as recon_top
does) for about half the blocks and one sample a clock for the rest.

fuzz_ahead (K60-274): the next block's edges are loaded while a block is predicted, into the other set (blocks up to
16x16; a larger one waits for its predecessor and takes set 0), from the third clock after the start on or later, with
gaps, and the block is started as soon as both are through. Same pixels, same clocks. It counts the loads that ran
beside an edge filter or upsampling pass of the block before.
"""
import json
import sys
from pathlib import Path
import os
import random
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

import intra_model as im

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import recon_whatif as rw

NL = int(os.environ.get("IP_LANES", "4"))
RULES = json.load(open(ROOT / "tools" / "recon_candidates" / "ip" / f"built_ip{NL}_fi.json"))["rules"]


async def watch_busy(dut):
    """busy is high from the clock after the start register to the clock before done, and low in every other clock."""
    since = None                                    # clocks since the one that took the start
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()                            # the inputs as that clock took them (they change 1 ns later), the outputs after it
        rst, start, done, busy = (int(x.value) for x in (dut.rst, dut.start, dut.done, dut.busy))
        since = None if rst or done else 0 if start else since + 1 if since is not None else None
        assert busy == (since is not None and since >= 1), f"busy {busy}, {since} clocks after the start, done {done}"


async def load_edges(dut, above, left, tl, grp):
    if grp:
        for idx in range(0, len(above), 4):
            dut.edge_we4.value = 1; dut.edge_idx.value = idx
            dut.edge_data4.value = sum(v << (PW * l) for l, v in enumerate(above[idx:idx + 4]))
            await RisingEdge(dut.clk)
        dut.edge_we4.value = 0
    else:
        for idx, v in enumerate(above):
            dut.edge_we.value = 1; dut.edge_side.value = 0; dut.edge_idx.value = idx; dut.edge_data.value = v
            await RisingEdge(dut.clk)
    for idx, v in enumerate(left):
        dut.edge_we.value = 1; dut.edge_side.value = 1; dut.edge_idx.value = idx; dut.edge_data.value = v
        await RisingEdge(dut.clk)
    dut.edge_we.value = 1; dut.edge_side.value = 2; dut.edge_idx.value = 0; dut.edge_data.value = tl
    await RisingEdge(dut.clk)
    dut.edge_we.value = 0
    dut.edge_we4.value = 0
    await Timer(1, "ns")


async def run_block(dut, w, h, roff, dc_only):
    dut.start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.start.value = 0
    got = [[None] * w for _ in range(h)]
    n = 0
    cycles = 0
    while True:
        await RisingEdge(dut.clk)
        cycles += 1
        await ReadOnly()
        if int(dut.out_valid.value):
            x, y = int(dut.out_x.value), int(dut.out_y.value)
            v16 = int(dut.out_pix16.value); be = int(dut.out_be16.value)
            lo = (4 * roff + x) & 15
            cnt = bin(be).count("1")
            assert be == ((1 << cnt) - 1) << lo and cnt in (4, 8, 16) and cnt <= w, f"group at ({x},{y}): be {be:04x}, run offset {lo}, w {w}"
            for l in range(cnt):
                assert got[y][x + l] is None, f"pixel ({x + l},{y}) written twice"
                got[y][x + l] = (v16 >> ((lo + l) * PW)) & PMASK
            n += cnt
            assert not dc_only, "a pixel group from a dc_only block"
            assert int(dut.done.value) == (n == w * h), "done is raised with the last group and only then"
        if int(dut.done.value):
            break
        await Timer(1, "ns")
        assert cycles < 20000, "no done"
    await Timer(1, "ns")
    if dc_only:                                     # the value on dc_out stands for the whole block
        return [[int(dut.dc_out.value)] * w for _ in range(h)], cycles
    assert n == w * h, f"got {n} pixels, expected {w*h}"
    return got, cycles


def gen_case(rng):
    # three in ten blocks are aimed (AV1-30): small ones with upsampled edges, whose entries -2 and -1 only a few pixels read, and the DC of
    # both edges of a 2:1 or 4:1 block at values up to the largest, which is the only use of the upper bits of the two divisions. One in fifty is
    # 64x64 with an angle that reads past a side: the only edge of 129 samples to filter, the one that needs the top bit of the filter's length
    aim = rng.choice(["up", "up", "dc"]) if rng.random() < 0.3 else "long" if rng.random() < 0.03 else None
    log2w, log2h = (rng.randint(2, 3), rng.randint(2, 3)) if aim == "up" else (6, 6) if aim == "long" else (rng.randint(2, 6), rng.randint(2, 6))
    while abs(log2w - log2h) > 2 or (aim == "dc" and log2w == log2h):
        log2h = rng.randint(2, 6)
    w, h = 1 << log2w, 1 << log2h
    bd = rng.choice([8, 10])
    mx = (1 << bd) - 1
    style = rng.random()
    if style < 0.3:      # smooth ramp + noise
        base = rng.randint(0, mx); slope = rng.uniform(-3, 3)
        above = [max(0, min(mx, int(base + slope * i + rng.gauss(0, 3)))) for i in range(w + h)]
        left = [max(0, min(mx, int(base + slope * 0.7 * i + rng.gauss(0, 3)))) for i in range(w + h)]
        tl = max(0, min(mx, int(base + rng.gauss(0, 3))))
    elif style < 0.6:    # random
        above = [rng.randint(0, mx) for _ in range(w + h)]
        left = [rng.randint(0, mx) for _ in range(w + h)]
        tl = rng.randint(0, mx)
    else:                # extremes
        vals = [0, mx, mx // 2, 1, mx - 1]
        above = [rng.choice(vals) for _ in range(w + h)]
        left = [rng.choice(vals) for _ in range(w + h)]
        tl = rng.choice(vals)
    use_fi = (rng.random() < 0.12) and log2w <= 5 and log2h <= 5
    mode = rng.randint(0, 12)
    delta = rng.randint(-3, 3) if im.is_directional(mode) else 0
    fimode = rng.randint(0, 4)
    have_left, have_above = rng.choice([(1, 1), (1, 1), (1, 1), (1, 0), (0, 1), (0, 0)])
    if aim == "up":
        use_fi = False
        mode, delta = rng.choice([(1, -3), (1, -2), (1, -1), (1, 1), (1, 2), (1, 3), (2, -3), (2, -2), (2, -1), (2, 1), (2, 2), (2, 3),
                                  (3, 3), (4, 0), (5, -3), (5, 0), (5, 3), (6, -3), (6, 0), (6, 3), (7, 0), (8, 0), (8, 3)])
    elif aim == "dc":
        use_fi, mode, delta, have_left, have_above = False, 0, 0, 1, 1
        lo = rng.randint(0, mx)
        above = [rng.randint(lo, mx) for _ in range(w + h)]; left = [rng.randint(lo, mx) for _ in range(w + h)]
    elif aim == "long":
        use_fi, have_left, have_above = False, 1, 1
        mode, delta = rng.choice([(1, -3), (1, -1), (2, 1), (2, 3), (3, 0), (7, 0), (8, 0)])
        above = [rng.choice((0, mx)) for _ in range(w + h)]; left = [rng.choice((0, mx)) for _ in range(w + h)]
    # spec edge replication when a side is unavailable (the caller's job; mirror it here)
    if not have_above and have_left:
        above = [left[0]] * (w + h); tl = left[0]
    elif have_above and not have_left:
        left = [above[0]] * (w + h); tl = above[0]
    elif not have_above and not have_left:
        above = [(1 << (bd - 1)) - 1] * (w + h); left = [(1 << (bd - 1)) + 1] * (w + h); tl = 1 << (bd - 1)
    if use_fi:                                              # filter-intra comes with DC_PRED only (5.11.24)
        mode, delta = 0, 0
    ft = rng.randint(0, 1)
    efe = 1 if aim in ("up", "long") else rng.choice([1, 1, 1, 0])
    dc_only = int(mode == 0 and not use_fi and rng.random() < 0.3)      # a CfL block's DC: the value alone
    roff = rng.randrange(0, 4, w // 4) if w < 16 else 0     # the block's x in its run of 16: a multiple of its width
    grp = rng.random() < 0.5
    apx = rng.choice([w, w, w, max(4, w - 4 * rng.randint(1, w // 4))])
    lpx = rng.choice([h, h, h, max(4, h - 4 * rng.randint(1, h // 4))])
    if aim == "long":
        apx, lpx = w, h
    return dict(log2w=log2w, log2h=log2h, w=w, h=h, bd=bd, above=above, left=left, tl=tl, use_fi=use_fi,
                mode=mode, delta=delta, fimode=fimode, have_left=have_left, have_above=have_above,
                ft=ft, efe=efe, apx=apx, lpx=lpx, roff=roff, grp=grp, dc_only=dc_only)


@cocotb.test()
async def fuzz_vs_model(dut):
    iters = int(os.environ.get("IPRED_ITERS", "300"))
    rng = random.Random(int(os.environ.get("IPRED_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1
    dut.start.value = 0
    dut.edge_we.value = 0
    dut.edge_we4.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    cocotb.start_soon(watch_busy(dut))
    from collections import Counter
    seen = Counter(); clocks = 0
    for it in range(iters):
        c = gen_case(rng)
        exp = im.predict_intra(c["above"], c["left"], c["tl"], c["mode"], c["log2w"], c["log2h"], c["bd"],
                               have_left=c["have_left"], have_above=c["have_above"], angle_delta=c["delta"],
                               enable_intra_edge_filter=c["efe"], filter_type=c["ft"],
                               use_filter_intra=c["use_fi"], filter_intra_mode=c["fimode"],
                               above_px=c["apx"], left_px=c["lpx"])
        params = dict(mode=c["mode"], use_filter_intra=int(c["use_fi"]), filter_intra_mode=c["fimode"],
                      angle_delta=c["delta"] & 7, log2w=c["log2w"], log2h=c["log2h"], bit_depth=c["bd"],
                      have_left=c["have_left"], have_above=c["have_above"], filter_type=c["ft"],
                      edge_filter_en=c["efe"], above_px=c["apx"], left_px=c["lpx"], run_off=c["roff"], dc_only=c["dc_only"],
                      edge_log2w=c["log2w"], edge_log2h=c["log2h"])
        for k, v in params.items():                # before the edges: the block sums the DC edges as they are written
            getattr(dut, k).value = v
        # only the samples the prediction reads are loaded, as recon_top does (K60-173): the above row to w, on to
        # w + h for a directional mode below 90 degrees, the left column to h, on to h + w above 180; the rest of the
        # block's edge store keeps whatever the blocks before left there
        pa = (im.MODE_TO_ANGLE[c["mode"]] + 3 * c["delta"]) if im.is_directional(c["mode"]) and not c["use_fi"] else 90
        na = c["w"] + (c["h"] if pa < 90 else 0); nl = c["h"] + (c["w"] if pa > 180 else 0)
        await load_edges(dut, c["above"][:na], c["left"][:nl], c["tl"], c["grp"])
        if rng.random() < 0.05:                    # a reset in the middle of a block; then the same block from its first edge on
            dut.start.value = 1; await RisingEdge(dut.clk); await Timer(1, "ns"); dut.start.value = 0
            for _ in range(rng.randint(0, 60)):
                await RisingEdge(dut.clk)
                await Timer(1, "ns")
                if int(dut.done.value):
                    break
            dut.rst.value = 1; await RisingEdge(dut.clk); await Timer(1, "ns"); dut.rst.value = 0
            for _ in range(3):
                assert not int(dut.out_valid.value) and not int(dut.done.value), "an output after the reset"
                await RisingEdge(dut.clk); await Timer(1, "ns")
            await load_edges(dut, c["above"][:na], c["left"][:nl], c["tl"], c["grp"])
        got, cycles = await run_block(dut, c["w"], c["h"], c["roff"], c["dc_only"])
        # R_IP_W counts the clock recon_top's start is seen in and the clock done is seen in; the loop above counts
        # from the start register to the done pulse: two fewer
        pang = (im.MODE_TO_ANGLE[c["mode"]] + 3 * c["delta"]) if im.is_directional(c["mode"]) else 0
        rule = int(rw.ip_w_clocks(c["w"], c["h"], c["mode"], bool(c["use_fi"]), bool(c["have_above"]), bool(c["have_left"]), pang,
                                  c["ft"], c["apx"], c["lpx"], bool(c["efe"]), RULES, dc_only=bool(c["dc_only"]))[0])
        clocks += rule
        tag = "dc_only" if c["dc_only"] else "fi%d" % c["fimode"] if c["use_fi"] else ("m%d/%+d" % (c["mode"], c["delta"]) if im.is_directional(c["mode"]) else "m%d" % c["mode"])
        if got != exp:
            bad = [(i, j, got[i][j], exp[i][j]) for i in range(c["h"]) for j in range(c["w"]) if got[i][j] != exp[i][j]]
            raise AssertionError(f"case {it} {tag} {c['w']}x{c['h']} bd{c['bd']} hl{c['have_left']} ha{c['have_above']} "
                                 f"ft{c['ft']} efe{c['efe']} apx{c['apx']} lpx{c['lpx']}: {len(bad)} bad, first {bad[:8]}\n"
                                 f"above={c['above'][:12]}.. left={c['left'][:12]}.. tl={c['tl']}")
        assert cycles == rule - 2, (f"case {it} {tag} {c['w']}x{c['h']} hl{c['have_left']} ha{c['have_above']} ft{c['ft']} efe{c['efe']} "
                                    f"apx{c['apx']} lpx{c['lpx']}: {cycles} clocks from start register to done, the rule says {rule} - 2")
        seen[tag] += 1
    dut._log.info(f"OK: {iters} blocks match the model, each in the clocks of the rule (NL {NL}, R_IP_W {clocks} in all); kinds: {dict(seen)}")


def expected(c):
    return im.predict_intra(c["above"], c["left"], c["tl"], c["mode"], c["log2w"], c["log2h"], c["bd"],
                            have_left=c["have_left"], have_above=c["have_above"], angle_delta=c["delta"],
                            enable_intra_edge_filter=c["efe"], filter_type=c["ft"], use_filter_intra=c["use_fi"],
                            filter_intra_mode=c["fimode"], above_px=c["apx"], left_px=c["lpx"])


def rule_clocks(c):
    pang = (im.MODE_TO_ANGLE[c["mode"]] + 3 * c["delta"]) if im.is_directional(c["mode"]) else 0
    return int(rw.ip_w_clocks(c["w"], c["h"], c["mode"], bool(c["use_fi"]), bool(c["have_above"]), bool(c["have_left"]), pang,
                              c["ft"], c["apx"], c["lpx"], bool(c["efe"]), RULES, dc_only=bool(c["dc_only"]))[0])


@cocotb.test()
async def fuzz_ahead(dut):
    iters = int(os.environ.get("IPRED_ITERS", "300"))
    rng = random.Random(1000 + int(os.environ.get("IPRED_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1; dut.start.value = 0; dut.edge_we.value = 0; dut.edge_we4.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    cocotb.start_soon(watch_busy(dut))
    n_ahead = n_pass = n_big = n_wait = n_scr = 0

    async def load(c, set_, wait):
        nonlocal n_pass
        for _ in range(wait):
            await RisingEdge(dut.clk)
        dut.edge_set.value = set_; dut.edge_log2w.value = c["log2w"]; dut.edge_log2h.value = c["log2h"]
        pa = (im.MODE_TO_ANGLE[c["mode"]] + 3 * c["delta"]) if im.is_directional(c["mode"]) and not c["use_fi"] else 90
        above = c["above"][:c["w"] + (c["h"] if pa < 90 else 0)]; left = c["left"][:c["h"] + (c["w"] if pa > 180 else 0)]
        beside = False
        todo = [(4, i, sum(v << (PW * l) for l, v in enumerate(above[i:i + 4]))) for i in range(0, len(above), 4)]
        todo += [(1, i, v) for i, v in enumerate(left)] + [(2, 0, c["tl"])]
        while todo:
            if rng.random() < 0.2:                       # a clock without a landing (the read port taken, a sample not written yet)
                dut.edge_we.value = 0; dut.edge_we4.value = 0
            else:
                side, idx, v = todo.pop(0)
                dut.edge_we4.value = int(side == 4); dut.edge_we.value = int(side != 4); dut.edge_idx.value = idx
                if side == 4: dut.edge_data4.value = v
                else: dut.edge_side.value = side; dut.edge_data.value = v
            await RisingEdge(dut.clk)
            beside |= 2 <= int(dut.state.value) <= 7     # S_CORNER .. S_UP_DONE
        dut.edge_we.value = 0; dut.edge_we4.value = 0
        n_pass += beside

    def params(c, set_):                             # at the start: by then the loader may be at the next block
        for k, v in dict(mode=c["mode"], use_filter_intra=int(c["use_fi"]), filter_intra_mode=c["fimode"], angle_delta=c["delta"] & 7,
                         log2w=c["log2w"], log2h=c["log2h"], bit_depth=c["bd"], have_left=c["have_left"], have_above=c["have_above"],
                         filter_type=c["ft"], edge_filter_en=c["efe"], above_px=c["apx"], left_px=c["lpx"], run_off=c["roff"],
                         dc_only=c["dc_only"], start_set=set_).items():
            getattr(dut, k).value = v

    async def scribble(set_):
        """The set is free 5 clocks after rd_end on the port (recon_top's earliest edge write of the next load): from then on
        random writes into it, which the block still predicted must not see."""
        nonlocal n_scr
        while True:
            await RisingEdge(dut.clk); await Timer(1, "ns")
            if int(dut.rd_end.value):
                break
        for _ in range(5):
            await RisingEdge(dut.clk)
        n_scr += 1
        for _ in range(12):
            await Timer(1, "ns")
            grp = rng.random() < 0.3
            dut.edge_set.value = set_; dut.edge_we4.value = int(grp); dut.edge_we.value = int(not grp); dut.edge_side.value = rng.randint(0, 1)
            dut.edge_idx.value = rng.randrange(0, 8) * 4 if grp else rng.randrange(0, 32)
            dut.edge_data.value = rng.randrange(PMASK + 1); dut.edge_data4.value = rng.getrandbits(4 * PW)
            await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.edge_we.value = 0; dut.edge_we4.value = 0

    c = gen_case(rng); st = 0
    await load(c, 0, 0)
    for it in range(iters):
        nx = gen_case(rng)
        small = nx["w"] <= 16 and nx["h"] <= 16
        exp, rule = expected(c), rule_clocks(c)
        nst = (1 - st) if small else 0
        await Timer(1, "ns")
        ld = cocotb.start_soon(load(nx, nst, rng.choice([1, 3, 3, 4, 7, 15, 40]))) if small else None
        if small and rng.random() < 0.4:             # c is loaded and waits, the next one is loaded beside it, in part or whole
            for _ in range(rng.choice([1, 2, 5, 12, 30, 90])):
                await RisingEdge(dut.clk)
            await Timer(1, "ns"); n_wait += 1
        params(c, st)
        scr = cocotb.start_soon(scribble(st)) if ld is None else None
        got, cycles = await run_block(dut, c["w"], c["h"], c["roff"], c["dc_only"])
        what = f"case {it} mode {c['mode']}/{c['delta']} fi{int(c['use_fi'])} {c['w']}x{c['h']} set {st}, next {nx['w']}x{nx['h']}"
        if got != exp:
            bad = [(i, j, got[i][j], exp[i][j]) for i in range(c["h"]) for j in range(c["w"]) if got[i][j] != exp[i][j]]
            raise AssertionError(f"{what}: {len(bad)} bad, first {bad[:8]}")
        assert cycles == rule - 2, f"{what}: {cycles} clocks, the rule says {rule} - 2"
        if ld is not None:
            await ld; n_ahead += 1
        else:
            await scr
            await load(nx, nst, 0); n_big += 1
        c, st = nx, nst
    assert n_ahead > iters // 4 and n_wait > iters // 20 and n_scr > iters // 4 and n_pass > iters // 40, f"too few loads ahead ({n_ahead}) or beside an edge pass ({n_pass}) or a waiting block ({n_wait})"
    dut._log.info(f"OK: {iters} blocks with the next one's edges loaded ahead: {n_ahead} ahead, {n_pass} of them beside an edge pass, {n_wait} begun before the block itself started, {n_big} not; {n_scr} sets written over as soon as they were free")
