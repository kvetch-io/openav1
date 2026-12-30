"""Fuzz the 2D inverse transform block against the spec model, over all 19 transform sizes and the
transform types the spec allows for each. Env: ITX2D_ITERS per size (default 6), ITX2D_SEED, ITX2D_SIZES / ITX2D_TYPES (comma lists) to narrow.

Every block's clocks from start to done are compared with the cost rule of tools/recon_whatif.py (itx_block, the
function the whole-clip what-if uses) under the rules of ITX2D_RULES (a candidate file; default
tools/recon_candidates/itx/c2_rtl_itx2d.json, the design in rtl/itx2d.sv, or with ITX_UNROLL=1 in the environment, which
builds the block with its unrolled engine, f2_rtl_itx2d_short.json): R_ITX_W of the transform FSM is these clocks
plus two. A change to the block's timing must change that file in the same commit.

The residual store holds two blocks (K60-218): each block's residual is read and checked while the next one is loaded and
transformed, as the decoder does it. A block that takes the whole store (needs_both) starts only when the one before has
been read, and the one after it only when it has been read itself.
"""
import math
import os
import random
import sys
from pathlib import Path

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer, ClockCycles

import itx_model as m

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import recon_whatif as rw  # noqa: E402

TW = int(os.environ.get("ITX_TW", "20"))
MASK = (1 << TW) - 1
UNROLL = int(os.environ.get("ITX_UNROLL", "0"))
RULES_FILE = os.environ.get("ITX2D_RULES") or str(Path(__file__).resolve().parent.parent / "tools/recon_candidates/itx"
                                                  / ("f2_rtl_itx2d_short.json" if UNROLL else "c2_rtl_itx2d.json"))
RULES = rw.load_candidate(RULES_FILE)["rules"]


def rule_clocks(tx_sz, tx_type, lossless, deq):
    """start-to-done clocks the cost rule gives this block: the census record the decoder would produce for it (rext =
    rows up to the last coefficient written, eob = 1 when nothing but position (0, 0) is written), R_ITX_W less two (the FSM sees start and done a clock late each)"""
    nz = [(i, j) for i, row in enumerate(deq) for j, v in enumerate(row) if v]
    rext = max((i for i, _ in nz), default=-1) + 1
    eob = 1 if all(p == (0, 0) for p in nz) else 2
    blk = {k: np.array([v]) for k, v in dict(txsz=tx_sz, resid=1, txtype=16 if lossless else tx_type, eob=eob, rext=rext).items()}
    return int(rw.itx_block(blk, RULES)[0]) - 2


def allowed_types(tx_sz):
    lw, lh = m.TX_WIDTH_LOG2[tx_sz], m.TX_HEIGHT_LOG2[tx_sz]
    types = []
    for t in range(16):
        row_cls = 0 if t in m.ROW_DCT else 1 if t in m.ROW_ADST else 2
        col_cls = 0 if t in m.COL_DCT else 1 if t in m.COL_ADST else 2
        ok = True
        if row_cls == 1 and lw > 4: ok = False      # ADST exists up to 16
        if col_cls == 1 and lh > 4: ok = False
        if row_cls == 2 and lw > 5: ok = False      # identity up to 32
        if col_cls == 2 and lh > 5: ok = False
        if ok:
            types.append(t)
    return types


def directed(tx_sz):
    """The corners the fuzz reaches by luck or not at all (docs/mutation-survey.md): (type, bit depth, coefficients).
      * only (0, 0) written, at both ends of the coefficient range: the scalar chain's clamp to the column range, which
        a 10-bit block of row shift 0 or 1 needs;
      * only row 0 written, more than one coefficient, every width: the column pass that is one multiplication up to 32
        columns and must not be taken for 64 (ITX2D_ITERS = 12 had no such 64-wide block);
      * odd multiples of 1024 and 2048, whose identity-16 and identity-4 products lie exactly between two results;
      * rows that come out within a few hundred of the column range's two ends, one coefficient a column (V_DCT: identity along the rows),
        which is where one wrong bit of the clamp between the passes shows; for the 64-wide lanes square waves of DCT rows (AV1-30);
      * every coefficient the bitstream can code written, small values: a valid bit or a multiplier lane that is wrong for one
        position, which the sparse blocks reach only by luck (AV1-30);
      * 16x16, 32x32, 64x64: the last coefficient in every row there is and one in the row before: the column pass must not lose a row (K60-292);
      * 4x4: twelve dense blocks with ADST4 both ways: one low bit of one of its products (K60-292);
      * 4x4, 8x8, 4x8: (0, 0) alone, for every bit of it a value whose result depends on that bit (K60-292)."""
    w, h = 1 << m.TX_WIDTH_LOG2[tx_sz], 1 << m.TX_HEIGHT_LOG2[tx_sz]
    nw, nh = min(w, 32), min(h, 32)
    rng = random.Random(1000 + tx_sz)
    zero = lambda: [[0] * w for _ in range(h)]
    for bd in (8, 10):
        lim = (1 << (7 + bd)) - 1
        for v in (lim, -lim - 1):
            d = zero(); d[0][0] = v
            yield 0, bd, d
    d = zero()
    for j in range(nw): d[0][j] = rng.randint(-300, 300)
    yield 0, 8, d
    for t in (9, 10, 11):                                    # IDTX, V_DCT, H_DCT: identity both ways, along rows, along columns
        if t in allowed_types(tx_sz):
            d = zero()
            for i in range(0, nh, 3):
                for j in range(0, nw, 3): d[i][j] = rng.choice([-3, -1, 1, 3]) * rng.choice([1024, 2048])
            yield t, 10, d
    if 10 in allowed_types(tx_sz):
        gain = {4: 5793 / 4096, 8: 2, 16: 2 * 5793 / 4096, 32: 4}[w] * (2896 / 4096 if abs(m.TX_WIDTH_LOG2[tx_sz] - m.TX_HEIGHT_LOG2[tx_sz]) == 1 else 1)
        for bd, end in ((8, 0), (10, 0), (10, 1), (10, -1)):          # each column near one end by luck, then all above, all below
            d = zero(); lim = 1 << (7 + bd)
            for j in range(nw):
                v = round((end * rng.randint(32800, 34000) or rng.choice([-1, 1]) * rng.randint(32300, 33000)) * (1 << m.TRANSFORM_ROW_SHIFT[tx_sz]) / gain)
                if -lim <= v < lim: d[rng.randrange(nh)][j] = v
            yield 10, bd, d
    if (w, h) == (64, 32):                                   # the only 64-wide size whose rows can pass the column range (row shift 1)
        for f in (1, 2):
            for sign in (1, -1):
                wave = [sign * 71000 * (1 if math.cos(math.pi * (2 * j + 1) * f / 128) > 0 else -1) for j in range(64)]
                d = zero(); i = rng.randrange(nh)
                for k in range(1, 32):
                    d[i][k] = max(-(1 << 17), min((1 << 17) - 1, round(sum(x * math.cos(math.pi * (2 * j + 1) * k / 128) for j, x in enumerate(wave)) / 32 * 4096 / 2896)))
                yield 0, 10, d
    if tx_sz == 0:
        for _ in range(12): yield 3, 10, [[rng.randint(-3000, 3000) for _ in range(4)] for _ in range(4)]
    if tx_sz in (2, 3, 4):
        for last in range(1, nh):
            d = zero()
            for i in (last - 1, last): d[i][rng.randrange(nw)] = rng.choice([-1, 1]) * rng.randint(1500, 3000)
            yield 0, 8, d
    if tx_sz in (0, 1, 5):
        out = lambda v: m.inverse_transform_2d([[v] + [0] * (w - 1)] + zero()[1:], tx_sz, 0, 10, False)[0][0]
        for b in range(17):
            v = next((v for v in (rng.randint(-60000, 60000) for _ in range(300)) if out(v) != out(v ^ (1 << b))), None)
            assert v is not None, f"tx_sz {tx_sz}: no coefficient (0, 0) found whose bit {b} matters"
            d = zero(); d[0][0] = v
            yield 0, 10, d
    for t in [t for t in (0, 9, 11) if t in allowed_types(tx_sz)]:
        yield t, 10, [[rng.choice([-1, 1]) * rng.randint(1, 60) if i < nh and j < nw else 0 for j in range(w)] for i in range(h)]


def needs_both(tx_sz, tx_type, deq):
    """64 wide, unless (0, 0) is the only coefficient written and the transform DCT both ways"""
    big = m.TX_WIDTH_LOG2[tx_sz] == 6
    return big and (tx_type != 0 or any(v for i, row in enumerate(deq) for j, v in enumerate(row) if (i, j) != (0, 0)))


def to_signed(x):
    return x - (1 << TW) if x >> (TW - 1) else x


@cocotb.test()
async def fuzz_vs_model(dut):
    iters = int(os.environ.get("ITX2D_ITERS", "6"))
    rng = random.Random(int(os.environ.get("ITX2D_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst.value = 1
    dut.start.value = 0
    dut.coef_we.value = 0
    dut.coef_addr.value = 0
    dut.coef_data.value = 0
    dut.res_row.value = 0; dut.res_re.value = 0          # read only when the port is addressed (HELD_JUNK: random bits otherwise)
    dut.coef_buf.value = 0; dut.res_buf.value = 0
    dut.res_off.value = 0; dut.res_flip.value = 0; dut.res_tw.value = 4
    runs16 = [0]
    reader, both, buf, overlapped = None, False, 0, 0
    dut.tx_sz.value = 0
    dut.tx_type.value = 0
    dut.bit_depth.value = 8
    dut.lossless.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)

    async def read_back(buf, tx_sz, tx_type, bd, lossless, exp, rnd):
        """the whole residual of the block in half buf"""
        w, h = 1 << m.TX_WIDTH_LOG2[tx_sz], 1 << m.TX_HEIGHT_LOG2[tx_sz]
        dut.res_buf.value = buf
        # the residual port may be addressed from the third clock after the one done is high in (K60-218)
        for _ in range(3): await RisingEdge(dut.clk)
        await Timer(1, "ns")
        got = [[0] * w for _ in range(h)]
        for i in range(h):
            for j in range(0, w, 16):
                dut.res_re.value = 1; dut.res_row.value = i; dut.res_off.value = j; dut.res_flip.value = 0; dut.res_tw.value = w
                await RisingEdge(dut.clk)                 # the port answers the cycle after the address
                await Timer(1, "ns")
                d16 = int(dut.res_data16.value)
                for c in range(j, min(w, j + 16)): got[i][c] = to_signed((d16 >> ((c - j) * TW)) & MASK)
        if got != exp:
            bad = [(i, j, got[i][j], exp[i][j]) for i in range(h) for j in range(w) if got[i][j] != exp[i][j]]
            rows_h = sorted({i for (i, j, e, g) in bad}); cols_h = sorted({j for (i, j, e, g) in bad})
            dut._log.error(f"mismatch rows {rows_h[:40]}{'...' if len(rows_h) > 40 else ''} cols {cols_h[:40]}{'...' if len(cols_h) > 40 else ''}")
            raise AssertionError(f"tx_sz {tx_sz} ({w}x{h}) type {tx_type} bd {bd} lossless {lossless}: "
                                 f"{len(bad)} mismatches, first {bad[:6]}")
        # the run of 16 columns (K60-139): every offset the residual add can ask for, plain and mirrored, on two rows
        for i in sorted({0, rnd.randrange(h)}):
            for off in range(-12, w, 4):
                for flip in (0, 1):
                    dut.res_re.value = 1; dut.res_row.value = i; dut.res_off.value = off & 0xFF; dut.res_flip.value = flip; dut.res_tw.value = w
                    await RisingEdge(dut.clk)
                    await Timer(1, "ns")
                    d16 = int(dut.res_data16.value); be = int(dut.res_be16.value)
                    for ln in range(16):
                        c = off + ln; inside = 0 <= c < w
                        assert (be >> ln) & 1 == int(inside), f"tx_sz {tx_sz} row {i} off {off} flip {flip}: be16[{ln}] = {(be >> ln) & 1}"
                        if inside:
                            g = to_signed((d16 >> (ln * TW)) & ((1 << TW) - 1)); e = exp[i][w - 1 - c if flip else c]
                            assert g == e, f"tx_sz {tx_sz} ({w}x{h}) row {i} off {off} flip {flip} lane {ln}: {g}, expected {e}"
                    runs16[0] += 1
        dut.res_re.value = 0

    checked = 0
    ndirected = 0
    clocks = 0
    paths = {"dc": 0, "flat": 0, "several groups": 0, "one group / stream": 0}
    sizes = [int(x) for x in os.environ.get("ITX2D_SIZES", "").split(",") if x] or list(range(19))
    only_types = [int(x) for x in os.environ.get("ITX2D_TYPES", "").split(",") if x]
    for tx_sz in sizes:
        lw, lh = m.TX_WIDTH_LOG2[tx_sz], m.TX_HEIGHT_LOG2[tx_sz]
        w, h = 1 << lw, 1 << lh
        types = allowed_types(tx_sz)
        if only_types: types = [t for t in types if t in only_types] or types
        good = 0
        extra = directed(tx_sz)
        while True:
            case = next(extra, None) if good >= iters else None
            if good >= iters and case is None:
                break
            lossless = (tx_sz == 0 and rng.random() < 0.25)
            tx_type = 0 if lossless else rng.choice(types)
            bd = rng.choice([8, 10, 10, 10] if TW >= 22 else [8, 10, 10])
            lim = (1 << (7 + bd)) - 1
            amp = rng.choice([30, 300, 3000, lim])
            nz_w, nz_h = min(w, 32), min(h, 32)
            deq = [[0] * w for _ in range(h)]
            density = rng.choice([0.05, 0.3, 1.0])
            # the non-zero extent: the whole block, or only its first rows and columns as a low eob leaves them (the
            # row pass runs the written rows only and the memory keeps the previous block's rows below them), or nothing
            # (5, 12, 20, 31: a last group that is not full; one coefficient at (0, 0): the scalar chain, S_DC)
            ext_h = rng.choice([nz_h, nz_h, 1, 1, 2, 3, 4, 8, 0, 5, 12, 20, 31])
            ext_w = rng.choice([nz_w, nz_w, 1, 2, 4, 8])
            if rng.random() < 0.12:
                ext_h = ext_w = 1; density = 1.0
            for i in range(min(nz_h, ext_h)):
                for j in range(min(nz_w, ext_w)):
                    if rng.random() < density:
                        deq[i][j] = max(-lim - 1, min(lim, rng.randint(-amp, amp)))
            if lossless:
                for i in range(4):
                    for j in range(4):
                        deq[i][j] = rng.randint(-600, 600)
            if case is not None:
                lossless = False; tx_type, bd, deq = case; ext_h = "directed"
            try:
                exp = m.inverse_transform_2d(deq, tx_sz, tx_type, bd, lossless)
            except m.Nonconformant:
                continue
            if any(not m.fits(v, TW) for row in exp for v in row):
                continue

            # load coefficients as the decoder does: clear, then only the non-zero ones (the valid bitmap is
            # sparse per row; 2026-10-13: a dense load hid a wrong-row valid-bit index in the streamed path)
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.coef_buf.value = buf
            dut.coef_clr.value = 1
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.coef_clr.value = 0
            for i in range(nz_h):
                for j in range(nz_w):
                    if deq[i][j] == 0:
                        continue
                    dut.coef_we.value = 1
                    dut.coef_addr.value = i * 32 + j
                    dut.coef_data.value = deq[i][j] & MASK
                    await RisingEdge(dut.clk)
            dut.coef_we.value = 0
            await Timer(1, "ns")
            # none to two clocks between the last coefficient and the start: what the block holds of (0, 0) stands still (AV1-30)
            for _ in range(checked % 3): await RisingEdge(dut.clk); await Timer(1, "ns")
            if (both or needs_both(tx_sz, tx_type, deq)) and reader is not None: await reader; await Timer(1, "ns")
            overlapped += reader is not None and not reader.done()
            dut.tx_sz.value = tx_sz
            dut.tx_type.value = tx_type
            dut.bit_depth.value = bd
            dut.lossless.value = 1 if lossless else 0
            dut.start.value = 1
            await ReadOnly(); less, dc = int(dut.t_less.value), int(dut.t_dc.value)      # what the caller is told in this clock
            await RisingEdge(dut.clk)
            await Timer(1, "ns")
            dut.start.value = 0
            ncyc = 0
            while True:
                await RisingEdge(dut.clk)
                ncyc += 1
                await ReadOnly()
                if int(dut.done.value) == 1:
                    break
                assert int(dut.busy.value) == 1, f"tx_sz {tx_sz} type {tx_type}: busy is low {ncyc} clocks after the start and nothing is done"
                await Timer(1, "ns")
                assert ncyc < 20000, f"tx_sz {tx_sz}: no done after {ncyc} cycles"
            if reader is not None: await reader              # the port is the last block's until it has been read
            else: await RisingEdge(dut.clk)
            await Timer(1, "ns")
            both = needs_both(tx_sz, tx_type, deq)
            reader = cocotb.start_soon(read_back(buf, tx_sz, tx_type, bd, lossless, exp, random.Random(rng.random())))
            buf ^= 1
            want = rule_clocks(tx_sz, tx_type, lossless, deq)
            nzrows = [i for i in range(h) if any(deq[i])]
            row_dct, col_dct = tx_type in m.ROW_DCT, tx_type in m.COL_DCT
            # shorter by the rows left out, and by the column pass's walk and levels where row 0 is alone (recon_top's wait for a late residual, K60-274)
            rows = max(nzrows, default=0) + 1
            lone = rows == 1 and not lossless and col_dct and w <= 32
            assert less == min(h, 32) - rows + (w + {4: 2, 8: 5, 16: 7, 32: 8, 64: 10}[h] if lone else 0), f"tx_sz {tx_sz} ({w}x{h}) type {tx_type}, rows up to {rows}: t_less {less}"
            assert dc == (not lossless and row_dct and col_dct and not any(deq[i][j] for i in range(h) for j in range(w) if i or j)), f"tx_sz {tx_sz} type {tx_type}: t_dc {dc}"
            if not lossless and row_dct and col_dct and all(not deq[i][j] for i in range(h) for j in range(w) if (i, j) != (0, 0)):
                paths["dc"] += 1
            elif not lossless and col_dct and nzrows in ([], [0]) and w <= 32:
                paths["flat"] += 1
            elif not lossless and (len(nzrows) and max(nzrows) + 1 > 64 // w or w > 64 // h):
                paths["several groups"] += 1
            else:
                paths["one group / stream"] += 1
            assert ncyc == want, (f"tx_sz {tx_sz} ({w}x{h}) type {tx_type} ll {int(lossless)} rows written {ext_h}: {ncyc} clocks, "
                                  f"the cost rule ({Path(RULES_FILE).name}) says {want}")
            if case is None: good += 1
            else: ndirected += 1
            checked += 1
            clocks += ncyc
            dut._log.info(f"tx_sz {tx_sz:2d} {w:2d}x{h:2d} type {tx_type:2d} bd {bd} ll {int(lossless)} ok in {ncyc} cycles")
    if reader is not None: await reader
    assert only_types or 2 * overlapped > checked, f"only {overlapped} of {checked} transforms ran beside a read"
    assert only_types or ndirected >= 3 * len(sizes), f"only {ndirected} directed blocks were conformant"
    dut._log.info(f"OK: {checked} blocks ({ndirected} directed) across 19 sizes match the spec model and the cost rule of {Path(RULES_FILE).name} "
                  f"({clocks} clocks); {runs16[0]} runs of 16 columns read; {overlapped} started while the block before was being read; paths {paths}")
