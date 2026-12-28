"""Clocks a segment line of the restoration stage (rtl/lr_stream.sv), by plane and by kind of unit (K60-32, docs/sgr-rate.md).
One 4:2:0 picture whose units are all of one kind (Wiener, none, or self-guided with both passes, radius 1 only, radius 2
only), luma and one chroma plane, 64- and 128-line superblocks, the input never held back. The samples are checked as in
test_lr_stream, whose driver this uses. A luma segment line is 8 samples, a chroma one 4; a stripe is 64 or 32 lines.
Prints a RATE line a case: clocks a line over the whole plane, and how far apart most lines left (the engine alone). A case that
takes more than LIMITS (as measured on 2026-12-27, 1 % on top) fails.
Env: LR_W, LR_H (default 480 x 256), LR_BD (10); LR_LIMITS=0: samples and places only, for a picture whose size has no limits here: a wide
one of a few rows (lr_stream_wide) reaches the high bits of the column number, which no other bench of the block does (K60-32).
far_sgr_lines counts the self-guided lines from sample 2,048 of the plane on."""
import collections
import os
import random
import types

import cocotb
import cocotb.utils
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import av1_tables as T
import lr_model as lrm
import test_lr_stream as ls

# clocks a segment line with superblocks of 64 and 128, by build (luma, or LR_CHROMA=1) and segment (8 or 4 samples): self-guided, and the others
LIMITS = {("luma", 8): ((4.81, 4.63), (1.25, 1.23)), ("luma", 4): ((4.47, 4.12), (1.46, 1.41)), ("chroma", 4): ((6.87, 6.43), (1.46, 1.41))}
KINDS = {"none": (0, 0), "wiener": (1, 0), "both passes": (2, 0), "r1 only": (2, 10), "r0 only": (2, 14)}      # unit type, parameter set


class NoGaps(random.Random):
    """the driver draws its input gaps with choice(): always none here"""
    def choice(self, seq):
        return 0.0 if seq == [0.0, 0.0, 0.3] else super().choice(seq)


@cocotb.test()
async def lr_rate(dut):
    W = int(os.environ.get("LR_W", "480")); H = int(os.environ.get("LR_H", "256")); bd = int(os.environ.get("LR_BD", "10")); mx = (1 << bd) - 1
    rng = NoGaps(1)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("band_start", "in_valid", "in_line", "in_y", "row0", "pic_rows", "n_blk", "n_col", "first_band", "last_band", "en", "plane", "ssx", "ssy",
              "pl_w", "pl_h", "u_log2", "u_rows", "u_cols", "lrr_rec", "out_hold", "bl_rd"):
        getattr(dut, s).value = 0
    dut.bit_depth.value = bd; dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 8)
    hdr = types.SimpleNamespace(BitDepth=bd, FrameHeight=H, UpscaledWidth=W, subsampling_x=1, subsampling_y=1, NumPlanes=3, LoopRestorationSize=[64, 32, 32],
                                FrameRestorationType=[1, 1, 0], MiRows=2 * ((H + 7) >> 3), MiCols=2 * ((W + 7) >> 3))
    cdef = [[[rng.randint(0, mx) for _ in range(W >> (p > 0))] for _ in range(H >> (p > 0))] for p in range(3)]
    dbl = [[[max(0, min(mx, v + rng.randint(-8, 8))) for v in row] for row in c] for c in cdef]
    gaps = collections.Counter(); last = [0]; far = [0, False, 0]                # far: lines, now self-guided, the first 4x4 column that counts

    async def spacing():
        n = 0
        while True:
            await RisingEdge(dut.clk); await ReadOnly(); n += 1
            if int(dut.out_valid.value):
                gaps[n - last[0]] += 1; last[0] = n
                far[0] += far[1] and int(dut.out_col.value) >= far[2]
    cocotb.start_soon(spacing())
    build = "chroma" if os.environ.get("LR_CHROMA") else "luma"
    cases = 0; over = []; sgr_lines = 0
    for kind, (t, st) in KINDS.items():
        keys = [(p, r, c) for p in range(2) for r in range(H // 64 + 1) for c in range(W // 64 + 1)]
        w0, w1 = (0, 40) if T.Sgr_Params[st][0] == 0 else (-20, 95) if T.Sgr_Params[st][2] == 0 else (-20, 60)
        state = types.SimpleNamespace(LrType=dict.fromkeys(keys, t), LrWiener={k: [[0 if k[0] else 3, -7, 15]] * 2 for k in keys},
                                      LrSgrSet=dict.fromkeys(keys, st), LrSgrXqd=dict.fromkeys(keys, (w0, w1)))
        post = lrm.LoopRestoration(hdr, state, dbl, cdef).apply()
        for p in ((1,) if os.environ.get("LR_CHROMA") else (0, 1)):
            for sb in (64, 128):
                stats = collections.Counter(); gaps.clear(); far[1:] = t == 2, 512
                await ls.one_plane(dut, hdr, state, dbl, cdef, post, p, sb, rng, f"{kind} plane {p} sb{sb}", stats)
                top = gaps.most_common(1)[0]
                dut._log.info(f"RATE {kind:12s} {'chroma' if p else 'luma':6s} sb{sb:3d}: {stats['nogap_clocks'] / stats['nogap_lines']:6.2f} clocks a line "
                              f"({stats['nogap_clocks']} / {stats['nogap_lines']}); most lines {top[0]} apart ({top[1]} of {sum(gaps.values())})")
                rate = stats["nogap_clocks"] / stats["nogap_lines"]; top_rate = LIMITS[build, 4 if p else 8][t != 2][sb == 128]
                cases += 1; sgr_lines += stats["nogap_lines"] if t == 2 else 0
                if os.environ.get("LR_LIMITS") != "0" and not 1 <= rate <= top_rate:
                    over.append(f"{kind} plane {p} sb{sb}: {rate:.2f} clocks a line, planned {top_rate}")
    assert not over, over
    dut._log.info(f"OK: {{'cases': {cases}, 'self_guided_lines': {sgr_lines}, 'far_sgr_lines': {far[0]}}}")
