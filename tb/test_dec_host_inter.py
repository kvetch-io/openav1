"""Inter streams through dec_host: the register map, the frame sequencer and the row flush, against the model
(tb/test_dec_inter.py is the same check through dec_top's ports). Every frame is decoded pipelined under the
sequencer, its final picture (after CDEF / super-res / loop restoration) is flushed row by row into the AXI
memory, and the references of later frames are read by ref_fetch from THOSE flushed pictures: the slot table
points at the flush targets, exactly as the board software will do (docs/picture-memory.md, step A). With
FRAME_URAM=1 FRAME_WIN=5 FRAME_WIN2=3 this is the U200 inter build's memory system in simulation.

The frame sequence follows tb/seq_model.py (inherited CDFs through the DEF window, segmentation map and motion
field through the band registers, slot table and ref_frame_idx through 0x400 / 0x600). Frames the window build
cannot take (sb128, 4:4:4 / 4:2:2, several tile columns, intra block copy) and frames outside TS_FRAMES are
decoded by the model only; a reference the RTL did not produce is loaded into the AXI memory at a slot address.
TS_FS_POLL / TS_FS_POLLS: clocks between two reads of FS_STATUS at the frame's end (50) and how many of them (2000).
TS_PIC_BERR=n: the first burst of the picture flush of the n-th frame decoded here is answered SLVERR; the frame's status and ERR bit 7 must show
it, the picture must be whole all the same (the slave took the bytes), and the next frame must show nothing.
TS_CLOCKS=1: whole pictures counted as the host does it (HR.PictureClocks) against the signals, clock for clock (ClockTruth, K60-302).
TS_FLUSH_SLOW=1: a run with a slow picture write channel (TS_AXI_HOLD=m_rf_axi_:w=..) and refused reads (FL_RDSTALL); it fails unless in every frame the
filter chain waited for a row of fb2's ring and reads of the flush were refused, by the RTL's own counters.
TS_NEED_RING=n: in at least n clocks the ring of the final picture (rtl/pic_ring.sv, one port a memory) was read by the flush and written by the chain.
TS_RD_BERR=n[,m]: every reference read of these frames (counted as decoded here) is answered SLVERR, with the right data, and
there is no soft reset after them (TS_NO_RST=1: after no frame, so that only the frame start tells the decoder that memory has changed, K60-281): ERR bit 4 must be up at the end of each of them and 0 at the end of the frame behind (AV1-21).
TS_SV_BERR=n: the last write of the n-th frame's CDF save is answered SLVERR; ERR bit 9 must be up at that frame's end and
until the next start, 0 right after it and at the next frame's end (AV1-21).
TS_FS_BERR=n: the last sideband write of the n-th frame decoded here (from 0) is answered SLVERR; FS_STATUS bit 1 must show
it at that frame's end and at no other. TS_FS_OFF=1: the sideband disabled (FS_CFG[0] = 0; streams of one frame, or
TS_FRAMES=0, since later frames would want it): bit 0 must still fall and nothing may be written.
TS_NEED_WARP=stream:fits/falls/global,..: the fewest warped strips of 64x64 and of 64x64s cut to 32x32 a stream must bring (HW8=2, K60-275), and
the fewest valid set-ups of global motion parameters (rtl/warp_setup.sv, K60-290)
TS_DRAM=<profile>[,key=value ..]: one DRAM in the chip's clocks behind all ports (tb/dram_model.py); [dram] lines at the end of a
frame's state load, of the frame, and of its flush.
TS_DRAM_FORK="41=today shared;18=lp5" (with TS_DRAM, one stream): one simulation a memory from one decode of the frames before. At each of
these frames the process forks a child a profile, which runs that frame alone and logs to TS_DRAM_FORK_DIR/<frame>-<profile>/log;
the parent only runs the model. At most TS_DRAM_FORK_MAX (3) children at a time.
TS_NEED_IBC=stream:mark[+mark..],..: the block copies each stream must bring on frames that ran on the RTL (copies, half: chroma with a
half sample in x, x0 / x1: of those, from chroma column 0 / 1); every stream of the run must be in the list.
TS_NEED=[stream/]name:n[,..]: what the frames that ran on the RTL must bring, or the run fails (tb/features.py has the names and the reason).
Env: TS_IVF=a.obu[,b.obu] and / or TS_SEEDS=n[,n] with TS_W, TS_H (generated one-frame streams), TS_FRAMES, TD_DEBUG.
"""
import json
import os
import random
import sys
import time
from pathlib import Path
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge, ValueChange
from cocotb.utils import get_sim_time
FS_OFF = os.environ.get("TS_FS_OFF") == "1"
CLK_NS = 10                                                  # Clock(dut.clk, 10, unit="ns") below

import dec_host_tb as TH                                     # noqa: E402
import features                                              # noqa: E402
import test_dec_top as TD                                    # noqa: E402
import test_dec_inter as TI                                  # noqa: E402
import test_tile_syntax as TT                                # noqa: E402
import seq_model as sm                                       # noqa: E402
from tile_model import T                                     # noqa: E402
import cdf_map as M                                          # noqa: E402
import ref_pics as ref_check
import obu_parser as op                                      # noqa: E402
import host_regs as HR                                       # noqa: E402
from host_regs import (R_START, HostDecoder, R_ID, R_CFG, R_DMA_STATUS, DMA_FLUSH_BUSY, DMA_ERR, dma_regs, unpack_dma, plane_size)   # noqa: E402
from axil import AxiLite                                     # noqa: E402
from axi_mem import AxiMem, ReadRate                                   # noqa: E402

NO_RST = os.environ.get("TS_NO_RST") == "1"
PAUSE = int(os.environ.get("TS_PAUSE", "0"))                  # clocks the host does nothing behind a frame's load, and once its picture and state are out: the decoder's clock stops (K60-289)
FLUSH_BASE = 0x80_0000_0000                                  # frame fi's picture at FLUSH_BASE + fi * FLUSH_STRIDE (40-bit space), or buffer k of TS_POOL
FLUSH_STRIDE = TI.SLOT_STRIDE
DEF_BASE = 0x7F_F000_0000                                    # the default CDF rows, one area per M.default_class (below the flush region, above the slots)
MF_SLOW = int(os.environ.get("TS_MF_SLOW", "0"))             # extra cycles on every read burst of a state area (MV words, segment
                                                             # map, CDF rows): the band projection then falls behind the tile engines
SEG_SLOW = int(os.environ.get("TS_SEG_SLOW", "0"))           # extra cycles on every read burst of a segment-id area alone: the map's
                                                             # bands then fall behind the engines without the CDF load paying for it
MODEL_FS_BASE = 0xC0_0000_0000                               # the state areas of frames only the model decoded: frame fi's at
MODEL_FS_STRIDE = 0x0400_0000                                # MODEL_FS_BASE + fi * MODEL_FS_STRIDE (outside the picture pool)


async def high_clocks(sig, total):
    """total[0] += the clocks sig is up."""
    while True:
        await RisingEdge(sig)
        t0 = get_sim_time("ns")
        await FallingEdge(sig)
        total[0] += round((get_sim_time("ns") - t0) / CLK_NS)


def sim_only(dut, name, get, none=0):
    """A counter that only a simulation build has. Built as synthesised (TS_NOCHECK) it is missing: `none` then, and the log says so once."""
    try:
        return get()
    except AttributeError:
        if os.environ.get("TS_NOCHECK") != "1":
            raise
        if name not in sim_only.said:
            sim_only.said.add(name); dut._log.info(f"TS_NOCHECK: {name} is not in the RTL as synthesised: taken as {none}, nothing is asked of it")
        return none


sim_only.said = set()


def rec_counts(dut):
    """The engines' block records so far, by extension words (tile_engines)."""
    ts = dut.u_dec.u_ts
    e = range(len(ts.s_valid))
    return [sum(int(ts.g_e[i].kx[n].value) for i in e) for n in range(1, 5)]


def engine_waits(dut):
    """(clocks in T_SB, clocks in S_HOLD) of all tile engines since the reset: a superblock's start and the end of a block with
    a palette take one clock each there unless they wait, for a band of the frame state or for a free colour-map slot."""
    engines = [dut.u_dec.u_ts.g_e[e].u_ts for e in range(int(os.environ.get("TE") or 1))]
    t_sb, s_hold = syn_enum("tile_syntax.sv", "t_t").index("T_SB"), syn_enum("blk_syntax.sv", "st_t").index("S_HOLD")
    return sum(int(e.perf_st[t_sb].value) for e in engines), sum(int(e.u_blk.perf_st[s_hold].value) for e in engines)


async def write_seq(ax, seq):
    for a, v in seq:
        await ax.write(a, v)


def store_entry(hdr, ph, planes, layout, gen):
    """What a slot holds: the model's picture (for the frames the model decodes alone) and where the RTL finds it.
    mem = the flushed picture's (base, stride) per plane, or None for a picture the RTL never produced: that one is
    loaded at the referencing SLOT's own address (slot_mem below), never cached here, because one entry sits in every
    slot the frame refreshed (test10316_84 frame 12: the key frame's entry, cached at slot 0's address, kept pointing
    there after the next model-only frame was loaded into slot 0). gen = the decoded-frame index that made the entry."""
    return dict(planes=planes, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=hdr, gen=gen,
                mem=[(b, stride) for b, stride, _, _ in layout] if layout else None)


def block_at(blocks, hdr, plane, x, y):
    """The model block holding sample (x, y) of a plane, as xcheck_frame reports it."""
    import av1_tables as T
    sx = hdr.subsampling_x if plane else 0
    sy = hdr.subsampling_y if plane else 0
    for b in blocks:
        if (b["c"] * 4) >> sx <= x < ((b["c"] * 4) + T.Block_Width[b["size"]]) >> sx and (b["r"] * 4) >> sy <= y < ((b["r"] * 4) + T.Block_Height[b["size"]]) >> sy:
            return (f"block r{b['r']} c{b['c']} size {b['size']} skip {b['skip']} inter {b.get('inter')} ymode {b['ymode']} ref {b.get('ref')} "
                    f"mvs {b.get('mvs')} mm {b.get('motion_mode')} ct {b.get('compound_type')} interp {b.get('interp')} seg {b['seg']}")
    return "no block"


async def cdf_save(ax, dut, cdf_area, engine, tag, stats, mem=None, clocks=None):
    """Stage B: engine `engine`'s CDF rows to cdf_area (START_SAVE), right after the context tile's row."""
    await write_seq(ax, HR.sv_regs(cdf_area, engine))
    t_sv = get_sim_time("ns")
    if mem is not None:                                      # TS_SV_BERR: this save's last write is answered with an error
        mem.bad_write = cdf_area + HR.CDF_AREA_BYTES - 1
    await ax.write(R_START, HR.START_SAVE)
    if clocks: await HR.count_on(ax, clocks.saving())
    for _ in range(20000):
        stv = await ax.read(HR.R_FS_STATUS)
        if stv & HR.FS_SV_DONE:
            break
        await ClockCycles(dut.clk, 20)
    else:
        raise AssertionError(f"{tag}: the CDF save never finished (FS_STATUS 0x{stv:08x})")
    assert bool(stv & HR.FS_SV_ERR) == (mem is not None), f"{tag}: CDF save: FS_STATUS 0x{stv:08x}, write answered with an error: {mem is not None}"
    if mem is not None:
        mem.bad_write = None
        stats["sv_bad"] = stats.get("sv_bad", 0) + 1
    stats["sv_frames"] = stats.get("sv_frames", 0) + 1
    stats["sv_cycles"] = stats.get("sv_cycles", 0) + int((get_sim_time("ns") - t_sv) / CLK_NS)


CLOCKS = os.environ.get("TS_CLOCKS")                        # 1; noflush: the host forgets to wait for the flush (the check must find it)


class ClockTruth:
    """TS_CLOCKS=1: a frame's clocks as the signals show them, against HR.PictureClocks as the host reads them (K60-302). Every change of dec_host's reasons to run
    is noted with its clock; a signal is up from the edge that sets it to the one that clears it.
    whole: from the edge at which the frame start is taken to the one at which the last of frame, flush and frame state ends (the last write is answered).
    Where the decoder's clock stops, the count from the first reading behind the start (this bench's bus: always the same clock) to where it stands still, less
    the hold and CONST, is exactly that, in every frame; where it does not (+gate_open, the card) the
    truth lies between the figure and slack clocks less."""
    CONST = -1

    def __init__(self, dut):
        self.dut, self.log = dut, []
        self.tasks = [cocotb.start_soon(self.note(s, k)) for s, k in ((dut.awake, "awake"), (dut.ld_busy, "ld"), (dut.ld_done_s, "ldd"), (dut.sv_pend, "sv0"), (dut.sv_busy, "sv"))]

    def now(self):
        return round(get_sim_time("ns") / CLK_NS)

    async def note(self, sig, k):
        self.log.append((self.now(), k, int(sig.value)))
        while True:
            await ValueChange(sig); await ReadOnly()
            self.log.append((self.now(), k, int(sig.value)))

    def spans(self, k, mask=1):
        """[[from, to]] of the clocks in which a signal (any bit of the mask) is up"""
        out, was = [], 0
        for t, n, v in self.log:
            if n == k:
                on = bool(v & mask)
                if on and not was: out.append([t, None])
                if was and not on: out[-1][1] = t
                was = on
        return [s for s in out if s[1] != s[0]]

    async def check(self, ax, clocks, tag, stats):
        for t in self.tasks: t.cancel()
        hist = {}
        for i, n in enumerate(HR.RECON_BST):
            await ax.write(HR.R_PERF_SEL, 32 + i); await ax.read(HR.R_PERF_VAL); hist[n] = await ax.read(HR.R_PERF_VAL)
        await ax.write(HR.R_PERF_SEL, 59); await ax.read(HR.R_PERF_VAL); await ax.read(HR.R_PERF_VAL); tile_c = await ax.read(HR.R_PERF_VAL)
        c = clocks.columns(hist)
        (whole,), rows, saves, loads = self.spans("awake", 0b001110), self.spans("awake", 0b010000), self.spans("sv"), self.spans("ld")
        assert whole[1], f"{tag}: the host counts the picture as over, and the decoder still works on it"
        ld_end = next(t for t, n, v in self.log if n == "ldd" and v and t > loads[0][0])       # the host goes on here; a segment map follows band by band beside the tiles
        n = lambda s: s[1] - s[0]
        tiles = sum(map(n, rows)); tail = whole[1] - rows[-1][1]
        asked = self.spans("sv0")                            # from its START on: the save waits until the frame state's last row is written
        between = sum(s[1] - a[0] for a, s in zip(asked, saves) if s[1] <= rows[-1][0])
        pic, load = tiles + between + tail, ld_end - loads[0][0]
        gate = self.dut.u_gate; hold = int(gate.f_hold.value); opened = bool(int(gate.f_open.value))
        exact = clocks.hi - clocks.c1 + sum(v for k, v in hist.items() if k != "B_IDLE") - hold
        self.dut._log.info(f"TS_CLOCKS {tag}: whole {n(whole)} (register {c['C_start_to_end']}, less hold from c1 {exact}: {exact - n(whole):+d}), picture {pic} ({c['C_picture']}: {c['C_picture'] - pic:+d}), "
                           f"load {load} ({c['C_load']}: {c['C_load'] - load:+d}), tail {tail} ({c['C_tail']}), tiles {tiles} ({tile_c}) in {len(rows)} rows, save between rows {between}, slack {c['C_slack']}, frozen {c['C_frozen']}")
        assert tile_c == tiles, f"{tag}: T_tile_busy {tile_c}, the signal was up for {tiles}"
        assert c["C_frozen"] == (not opened), f"{tag}: the count {'stands' if c['C_frozen'] else 'does not stand'} still"
        if not opened:
            assert exact - n(whole) == self.CONST, f"{tag}: START to the last answer: {n(whole)} clocks, by the registers {exact - self.CONST}"
        extra = hold + 8 if not opened else 0                # the figure as the host gives it has them in
        assert 0 <= c["C_start_to_end"] - n(whole) <= c["C_slack"] + extra, f"{tag}: whole {n(whole)}, register {c['C_start_to_end']}, slack {c['C_slack']}"
        assert 0 <= c["C_load"] - load <= c["C_slack"], f"{tag}: load {load}, register {c['C_load']}"
        assert 0 <= c["C_picture"] - pic <= c["C_slack"] + extra + sum(n(s) // 100 + 600 for s in rows), f"{tag}: picture {pic}, register {c['C_picture']}"      # a row's end is seen by a poll of 128 clocks and more
        for k, v in dict(clock_frames=1, clock_rows=len(rows), clock_saves=int(between > 0), clock_exact=int(not opened)).items():
            stats[k] = stats.get(k, 0) + v
        stats["clock_tail_most"] = max(stats.get("clock_tail_most", 0), tail)


def dram_forks():
    """TS_DRAM_FORK: {frame: [profile, ..]}"""
    return {int(p_.split("=", 1)[0]): p_.split("=", 1)[1].split() for p_ in os.environ.get("TS_DRAM_FORK", "").split(";") if p_}


def reap(kids, most, log):
    """Wait until at most `most` children run; a child that wrote no OK line has failed."""
    while len(kids) > most:
        pid, _ = os.wait()
        d_ = kids.pop(pid, None)
        if d_:
            ok = "[fork] OK" in open(d_ + "/log", errors="replace").read()
            log(f"[fork] {d_}: {'OK' if ok else 'FAILED'}")
            if not ok:
                reap.bad.append(d_)


reap.bad = []


RD_BERR = [int(v) for v in os.environ.get("TS_RD_BERR", "").split(",") if v]


async def err_seq(ax, stats, when, err=None):
    """TS_SV_BERR: ERR from the end of the frame with the failed save to the end of the next one, looked at as a whole."""
    err = await ax.read(HR.R_ERR) if err is None else err
    seq, k = stats.setdefault("err_seq", []), int(os.environ["TS_SV_BERR"])
    if stats["frames"] in (k, k + 1) and (seq or when == "end"):
        seq.append((when, hex(err)))
    if len(seq) == 4 and when == "end":
        want = [("end", "0x200"), ("before start", "0x200"), ("after start", "0x0"), ("end", "0x0")]
        assert seq == want, f"ERR around the frame start after a failed CDF save: {seq}, not {want}"


async def flush_compare(ax, mem, hdr, base, planes, tag, stats, pre=None, deblocked=None, blocks=None, visible=True, pic_bad=False):
    """After frame_done: wait for the row flush, then the memory image against the model's final picture (the visible
    picture; an intrabc frame's flush holds the whole decoded MI area, its own copy source, visible=False)."""
    seq, layout, total = dma_regs(hdr, base, visible=visible)
    st = await ax.poll(R_DMA_STATUS, DMA_FLUSH_BUSY, 0, 40_000_000, tag)
    if mem.dram:
        mem.dram.report(f"{tag} until flushed")
    assert bool(st & DMA_ERR) == pic_bad, f"{tag}: DMA error flag (DMA_STATUS 0x{st:08x}), bad picture write: {pic_bad}"
    err = await ax.read(HR.R_ERR)                            # the frame's held error bits: a valid stream has none (AV1-21)
    err &= ~(1 << 8 if "TS_FS_BERR" in os.environ else 0)       # that run's own bad write: looked at when the sideband is done
    assert bool(err >> 7 & 1) == pic_bad, f"{tag}: ERR 0x{err:x}, bad picture write: {pic_bad}"
    err &= ~(1 << 7)
    if RD_BERR:
        want = 0x10 if stats["frames"] in RD_BERR else 0
        stats.setdefault("rd_err", []).append(hex(err))
        fst, sta = await ax.read(HR.R_FS_STATUS), await ax.read(HR.R_STATUS)
        ax.dut._log.info(f"{tag}: ERR 0x{err:x} (due 0x{want:x}), STATUS bit 2 {sta >> 2 & 1}, FS_STATUS bit 8 {fst >> 8 & 1}")
        stats["rd_wrong"] = stats.get("rd_wrong", 0) + (err != want)
        err &= ~0x10                                         # judged when the frames are through, to see them all
    if "TS_SV_BERR" in os.environ:
        await err_seq(ax, stats, "end", err)
        err &= ~(1 << 9)                                     # judged in the sequence
    assert not err, f"{tag}: ERR 0x{err:x}: {[t for b, t in HR.ERR_NAMES.items() if err >> b & 1]}"
    assert not mem.errors, f"{tag}: AXI protocol errors: {mem.errors[:4]}"
    got = unpack_dma(hdr, mem.read(base, total), layout)
    bad = []
    for plane in range(hdr.NumPlanes):
        W, H = plane_size(hdr, plane, True)                              # compared: the visible picture
        assert len(planes[plane]) >= H and len(planes[plane][0]) >= W, f"{tag}: model picture {len(planes[plane][0])}x{len(planes[plane])} smaller than the picture {W}x{H}"
        for y in range(H):
            if got[plane][y] != planes[plane][y][:W]:
                bad += [(plane, y, x, got[plane][y][x], planes[plane][y][x]) for x in range(W) if got[plane][y][x] != planes[plane][y][x]]
        stats["pixels"] += W * H
    if bad:
        st2 = await ax.read(R_DMA_STATUS)
        ax.dut._log.info(f"{tag}: DMA_STATUS 0x{st2:08x} (rows flushed {st2 >> 16 & 0xFF}), {len(bad)} samples differ")
        # the pictures themselves, for a look offline (tools/mismatch.py): the flush, the model's final picture and, when
        # the caller has them, its pre-filter and deblocked pictures, cropped to the flush
        dpath = os.path.join(os.environ.get("TS_TEST_DIR") or ".", "mismatch_" + "".join(c if c.isalnum() else "_" for c in tag) + ".json")
        def crop(pic):
            return None if pic is None else [[list(map(int, pic[p_][y_][:layout[p_][2]])) for y_ in range(min(layout[p_][3], len(pic[p_])))]
                                             for p_ in range(hdr.NumPlanes)]
        with open(dpath, "w") as fh:
            json.dump({"tag": tag, "wh": [[int(layout[p_][2]), int(layout[p_][3])] for p_ in range(hdr.NumPlanes)],
                       "rtl": [[list(map(int, r_)) for r_ in got[p_]] for p_ in range(hdr.NumPlanes)], "model": crop(planes),
                       "pre": crop(pre), "deblocked": crop(deblocked), "bad": [list(map(int, b_)) for b_ in bad]}, fh)
        ax.dut._log.info(f"{tag}: mismatch dump {dpath}")
        # where: per (plane, superblock row, line within the row) counts, and what every frame buffer holds at the first ones
        hist = {}
        for plane, y, x, _, _ in bad:
            k = (plane, (y << (hdr.subsampling_y if plane else 0)) >> 6)
            hist[k] = hist.get(k, 0) + 1
        ax.dut._log.info(f"{tag}: differing samples per (plane, superblock row): {sorted(hist.items())}")
        lines = {}
        for plane, y, x, _, _ in bad:
            if plane == 0:
                lines[y] = lines.get(y, 0) + 1
        ax.dut._log.info(f"{tag}: plane 0 lines hit (y: count), first 24: {sorted(lines.items())[:24]}")
        if blocks:
            seen = set()
            for plane, y, x, got_v, exp_v in bad:
                blk = block_at(blocks, hdr, plane, x, y)
                if blk in seen:
                    continue
                seen.add(blk)
                ax.dut._log.info(f"{tag}: plane {plane} ({x},{y}) rtl {got_v} model {exp_v} pre {pre[plane][y][x] if pre is not None else None}: {blk}")
                if len(seen) >= 10:
                    break
        if pre is not None:
            ax.dut._log.info(f"{tag}: model pre-filter {[pre[p_][y_][x_] if y_ < len(pre[p_]) and x_ < len(pre[p_][0]) else None for p_, y_, x_, _, _ in bad[:6]]}, "
                             f"deblocked {[deblocked[p_][y_][x_] if y_ < len(deblocked[p_]) and x_ < len(deblocked[p_][0]) else None for p_, y_, x_, _, _ in bad[:6]]}, "
                             f"final {[e for _, _, _, _, e in bad[:6]]}")
    assert not bad, f"{tag}: flushed picture: {len(bad)} samples differ, first (plane, y, x, rtl, model): {bad[:8]}"
    return layout


# The ILA probe set of the ila-u200 debug build (fpga/u200/pre_opt_ila.tcl): hierarchical name under dec_host -> how to read it.
# Struct columns (ev_tx / t) are the tx_rec_t fields (TT.TX_FIELDS); the ILA exports them as <bus>[<field>].
ILA_PROBES = [
    "start", "u_dec/ev_kind", "u_dec/ev_pop", "u_dec/ev_sb_c", "u_dec/ev_sb_r", "u_dec/ev_tx", "u_dec/ev_blk", "u_dec/ev_valid",
    "u_dec/u_rc/a_valid", "u_dec/u_rc/aadd_x_r", "u_dec/u_rc/aadd_y_r", "u_dec/u_rc/add_r", "u_dec/u_rc/ci", "u_dec/u_rc/cj",
    "u_dec/u_rc/dq_ci2", "u_dec/u_rc/dq_cj2", "u_dec/u_rc/dq_out", "u_dec/u_rc/dq_v2", "u_dec/u_rc/fb4_q", "u_dec/u_rc/itx_addr",
    "u_dec/u_rc/itx_clr", "u_dec/u_rc/itx_data", "u_dec/u_rc/itx_done", "u_dec/u_rc/itx_start", "u_dec/u_rc/itx_we", "u_dec/u_rc/p_valid",
    "u_dec/u_rc/pci", "u_dec/u_rc/q_valid", "u_dec/u_rc/res_addr", "u_dec/u_rc/res_data4", "u_dec/u_rc/rs",
    "u_dec/u_rc/dq_n", "u_dec/u_rc/sd_valid", "u_dec/u_rc/t",
    "u_dec/u_ts/u_coef/c", "u_dec/u_ts/u_coef/cul", "u_dec/u_ts/u_coef/eob", "u_dec/u_ts/u_coef/glen", "u_dec/u_ts/u_coef/gx",
    "u_dec/u_ts/u_coef/level", "u_dec/u_ts/u_coef/cq_we", "u_dec/u_ts/u_coef/pos", "u_dec/u_ts/u_coef/cq_count",
    "u_dec/u_ts/u_coef/sign", "u_dec/u_ts/u_coef/st",
]
ILA_STRUCTS = {"u_dec/ev_tx": TT.TX_FIELDS, "u_dec/u_rc/t": TT.TX_FIELDS, "u_dec/ev_blk": TT.BLK_FIELDS}   # struct -> fields (twin-only columns are fine: the diff skips them)


async def ila_log(dut, path):
    """TS_ILA_LOG=<file>: the ILA probe set of the ila-u200 debug build, sampled every clk from the first ev_pop of the
    RTL-decoded frame for TS_ILA_N cycles (default 8192, the ILA depth), one hex value per column, so a capture off
    the card (the ILA CSV export) can be diffed against the twin cycle by cycle: tools/ila_diff.py <ila.csv> <this>."""
    n_max = int(os.environ.get("TS_ILA_N", "8192"))
    handles = []
    for name in ILA_PROBES:
        h = dut
        try:
            for part in name.split("/"):
                h = getattr(h, part)
            int(h.value)
        except Exception as e:                                   # not reachable through VPI: logged as NA
            dut._log.warning(f"ila_log: {name} unavailable ({e})")
            h = None
        handles.append((name, h))
    cols = []
    for name, h in handles:
        if name in ILA_STRUCTS:
            cols += [f"{name}[{f}]" for f, _ in ILA_STRUCTS[name]]
        else:
            cols.append(name)
    out = open(path, "w")
    out.write(",".join(cols) + "\n")
    armed = False
    n = 0
    while n < n_max:
        await cocotb.triggers.RisingEdge(dut.clk)
        if not armed:
            if int(dut.u_dec.ev_pop.value) != 1:
                continue
            armed = True
        row = []
        for name, h in handles:
            if h is None:
                row.append("NA" if name not in ILA_STRUCTS else ",".join(["NA"] * len(ILA_STRUCTS[name])))
                continue
            v = int(h.value)
            if name in ILA_STRUCTS:
                d = TT.unpack(ILA_STRUCTS[name], v)
                row += [f"{d[f]:x}" for f, _ in ILA_STRUCTS[name]]
            else:
                row.append(f"{v:x}")
        out.write(",".join(row) + "\n")
        n += 1
    out.close()
    dut._log.info(f"ila_log: {n} cycles -> {path}")


async def win_trace(dut, rc, spec):
    from cocotb.triggers import RisingEdge
    """TD_WINTRACE=<araddr hex>[,<min cycle>[,<before>[,<after>]]]: a ring of per-cycle snapshots of the reconstruction's
    scheduling state, dumped when the decoder issues a reference read at that address (after <min cycle>), with <after>
    more cycles. For a netlist replay that diverges in time at a known AR: what the RTL was waiting for just before it.
    2026-11-09, the mc-take gate rung (shard q2a: one fetch 36 cycles earlier in the netlist)."""
    import collections
    parts = spec.split(",")
    target = int(parts[0], 16); cmin = int(parts[1]) if len(parts) > 1 else 0
    before = int(parts[2]) if len(parts) > 2 else 120; after = int(parts[3]) if len(parts) > 3 else 60
    names = ["bst", "rs", "cur_slot", "t_slot", "ii_run", "blk_take", "tx_take", "ev_valid", "ev_kind", "ev_slot", "ev_taken", "nb_valid", "nb_slot",
             "nb_at_head", "pq_n", "run_go", "mc_start", "mc_busy", "mc_h_ready", "mc_v_active", "mc_done", "out_drained", "filt_free",
             "mk_hold", "tx_pending_other", "rf_req_valid", "rf_req_ready", "rf_done", "acc_cnt", "done_cnt", "run_v", "mc_out_valid"]
    sigs = [(n, getattr(rc, n)) for n in names if hasattr(rc, n)]
    arrs = [(n, getattr(rc, n)) for n in ("blk_ready_q", "pred_done", "blk_last_started", "runs_started", "runs_done") if hasattr(rc, n)]
    ring = collections.deque(maxlen=before); cyc = 0; left = -1
    try:
        q = dut.u_dec.u_ts.g_e[0].u_q                    # the event queue of engine 0 (rec_fifo)
    except Exception:
        q = None
    qn = ["in_valid", "in_kind", "in_ready", "ev_valid", "ev_kind", "ev_pop", "ev_slot", "ev_taken", "nb_valid", "nb_slot", "nb_at_head",
          "nb_pop", "count", "nb_idx", "nb_q_valid", "flush", "rst"]
    qs = [(n, getattr(q, n)) for n in qn] if q is not None else []
    def snap():
        v = " ".join(f"{n} {int(h.value)}" for n, h in sigs)
        a = " ".join(f"{n} {int(h[0].value)}/{int(h[1].value)}" for n, h in arrs)
        qq = " ".join(f"{n}={int(h.value):x}" for n, h in qs)        # the netlist harness's TP format (vector n = cycle - 1)
        return f"WT {cyc} ar {int(dut.m_axi_arvalid.value)}{int(dut.m_axi_arready.value)} 0x{int(dut.m_axi_araddr.value):x} | {v} | {a} | TPQ n={cyc - 1} {qq}"
    while True:
        await RisingEdge(dut.clk)
        cyc += 1
        line = snap()
        if left > 0:
            dut._log.info(line); left -= 1
            continue
        ring.append(line)
        if left < 0 and cyc >= cmin and int(dut.m_axi_arvalid.value) and int(dut.m_axi_araddr.value) == target:
            for l in ring: dut._log.info(l)
            ring.clear(); left = after


async def read_perf(ax):
    """Reconstruction's counters as the host reads them (PERF_SEL / PERF_VAL; HR.HostDecoder.read_recon_hist's sequence):
    {name: count since the decoder's last reset}."""
    out = {}
    sel = [(b + i, n) for b, names in ((0, HR.RECON_RS), (32, HR.RECON_BST), (64, HR.RECON_MC)) for i, n in enumerate(names)] + list(HR.RECON_WHY.items())
    for i, n in sel:
        await ax.write(HR.R_PERF_SEL, i)
        await ax.read(HR.R_PERF_VAL); await ax.read(HR.R_PERF_VAL)
        out[n] = await ax.read(HR.R_PERF_VAL)
    await ax.write(HR.R_PERF_SEL, HR.PACE_SEL)
    await ax.read(HR.R_PERF_VAL); await ax.read(HR.R_PERF_VAL)
    pace = HR.pace_sels(await ax.read(HR.R_PERF_VAL))
    assert len(pace) == 1 + 3 * int(os.environ.get("TE") or 1), f"the pace counters: {pace}"
    for i, n in pace:
        await ax.write(HR.R_PERF_SEL, i)
        await ax.read(HR.R_PERF_VAL); await ax.read(HR.R_PERF_VAL)
        out[n] = await ax.read(HR.R_PERF_VAL)
    return out


def copies_from_memory(decs):
    """How many of these tiles' intra block copies read a source line that has left the chip (rtl/ibc_here.sv): above the
    first line of the row store, which keeps the block's own superblock row and one of 128 lines or three of 64 above it.
    Those lines come from memory; a frame whose copies all reach lines still on the chip reads nothing."""
    host, n = int(os.environ.get("FRAME_WIN", "0") or 0), 0
    for d in decs:
        h = d.h
        sb, win = (7, 2) if h.use_128x128_superblock else (6, 4)
        for b in d.blocks:
            top = ((b["r"] * 4 >> sb) + 1 - win) << sb                       # first luma line still on the chip
            if not b["intrabc"] or host == 0 or top <= 0:
                continue
            # the source's own lines, no filter margin; a 4:2:0 chroma source line is half the luma one
            src = [b["r"] * 4 + (b["mv"][0] >> 3) < top]
            chroma = (b["r"] & 1 or T.Num_4x4_Blocks_High[b["size"]] > 1) and (b["c"] & 1 or T.Num_4x4_Blocks_Wide[b["size"]] > 1)
            if h.NumPlanes > 1 and h.subsampling_y and chroma:               # this block carries the chroma of its 8x8
                src.append((b["r"] >> 1) * 4 + (b["mv"][0] >> 4) < top >> 1)
            n += any(src)
    return n


IBC_MARKS = ("copies", "half", "x0", "x1")


def ibc_needs():
    """TS_NEED_IBC=stream:mark[+mark..][,..]: what each stream must bring, {file name: marks}. The list is the whole suite's (every
    shard gets it), and as a whole it must ask for a half-sample chroma copy and for sources at chroma columns 0 and 1."""
    needs = {}
    for e in filter(None, os.environ.get("TS_NEED_IBC", "").split(",")):
        name, _, marks = e.partition(":")
        name = Path(name).name.partition("@")[0]             # less the nightly's frame range
        needs[name] = marks.split("+")
        assert set(needs[name]) <= set(IBC_MARKS), f"TS_NEED_IBC: {e}: the marks are {IBC_MARKS}"
    if needs:
        asked = {m for v in needs.values() for m in v}
        assert asked >= {"half", "x0", "x1"}, f"TS_NEED_IBC: no stream of the suite is asked for {sorted({'half', 'x0', 'x1'} - asked)}"
    return needs


def ibc_census(decs, n):
    """Adds these tiles' intra block copies to n: all of them, those whose chroma has a half sample in x, and of those the
    ones whose source starts at the picture's chroma column 0 or 1 (ibc_fetch's patch then starts left of the picture)."""
    for d in decs:
        h = d.h
        for b in d.blocks:
            if not b["intrabc"]:
                continue
            n["copies"] += 1
            w4, h4 = T.Num_4x4_Blocks_Wide[b["size"]], T.Num_4x4_Blocks_High[b["size"]]
            chroma = (b["r"] & 1 or h4 > 1) and (b["c"] & 1 or w4 > 1)          # 4:2:0: this block carries the chroma of its 8x8
            if h.NumPlanes == 1 or not h.subsampling_x or not chroma or not b["mv"][1] & 15:
                continue
            n["half"] += 1
            x = (b["c"] >> 1) * 4 + (b["mv"][1] >> 4)
            if x in (0, 1):
                n[f"x{x}"] += 1


def check_perf(p, tag, decs):
    """What must hold between the counters whatever the stream: a wrong index or name on either side breaks one of these.
    decs: the model's tiles decoded so far in this frame."""
    clocks = sum(v for n, v in p.items() if n.startswith("B_"))
    slack = 20000                                    # the counters keep running while they are read one by one
    assert clocks > 0 and abs(clocks - sum(v for n, v in p.items() if n.startswith("R_"))) <= slack, f"{tag}: the two FSM histograms differ in total"
    assert p["M_idle_pipeline_busy"] + p["M_idle_pipeline_empty"] == p["W_no_block_record"], f"{tag}: idle split {p['M_idle_pipeline_busy']} + {p['M_idle_pipeline_empty']} != {p['W_no_block_record']}"
    assert p["M_strip_waits_run_queue"] + p["M_strip_waits_fetch_engine"] <= p["B_MC_FETCH"] + 2, f"{tag}: strip waits exceed B_MC_FETCH"
    assert p["M_fetch_and_filter"] + p["M_fetch_only"] + p["M_rf_engine_idle"] in range(clocks - slack, clocks + slack), f"{tag}: fetch engine busy + idle != clocks"
    assert p["M_fetch_and_filter"] + p["M_filter_only"] + p["M_filt_idle"] in range(clocks - slack, clocks + slack), f"{tag}: filter busy + idle != clocks"
    assert p["M_filt_h_and_v"] <= min(p["M_filt_h_busy"], p["M_filt_v_busy"]), f"{tag}: both sides busy more than either"
    n_sb = 0
    for d in decs:
        k = 5 if d.h.use_128x128_superblock else 4
        n_sb += -(-(d.h.MiRowEnd - d.h.MiRowStart) >> k) * -(-(d.h.MiColEnd - d.h.MiColStart) >> k)
    assert p["T_sb_events"] == n_sb, f"{tag}: {p['T_sb_events']} superblock events counted, the frame has {n_sb} superblocks (held for a superblock's place {p['H_superblocks']} clocks, by the row store {p['H_row_store']})"
    own = [v for n, v in p.items() if n.startswith("P_own")]
    assert 0 < max(own) and max(own) + p["P_late"] <= p["T_tile_busy"] + 16, f"{tag}: engines' own clocks {own} and {p['P_late']} late in {p['T_tile_busy']} of the tile rows"
    assert p["P_late"] <= max(v for n, v in p.items() if n.startswith("P_late") and n != "P_late"), f"{tag}: later than every engine"
    assert p["M_patch_multi_writes"] <= p["M_patch_writes"], f"{tag}: more writes of several words than writes"
    if p["B_MC_STRIP2"]:
        if any(d.h.allow_intrabc for d in decs):                # no other prediction from a picture in such a frame
            n = copies_from_memory(decs)
            assert (p["M_rf_reads"] > 0) == (n > 0), f"{tag}: {p['M_rf_reads']} memory reads, but {n} block copies reach above the row store"
        else:
            assert p["M_rf_reads"], f"{tag}: an inter frame without a memory read"
        assert p["M_rf_beats"] >= p["M_rf_reads"] and p["M_patch_writes"] and p["M_filt_h_busy"] and p["M_filt_v_busy"] and p["M_filt_out_clocks"], \
            f"{tag}: an inter frame with idle motion-compensation counters: { {n: v for n, v in p.items() if n.startswith('M_')} }"


# TS_PERF_CSV=<prefix>: the card's per-frame counter files from the simulation, in decode.py's formats, so
# tools/perf_compare.py can set a simulated frame beside the card's same frame: <prefix>perf.csv (one line a tile row:
# bytes, clocks from the row's start to tile done, PERF_SYN, PERF_REC) and <prefix>recon.csv (one line a frame: the
# reconstruction counters read after its last tile row, as HostDecoder.perf_note reads them on the card)
PERF_CSV = os.environ.get("TS_PERF_CSV", "")
PERF_COLS = list(HR.RECON_RS) + list(HR.RECON_BST) + list(HR.RECON_WHY.values()) + list(HR.RECON_MC)   # decode.py's column order,
PERF_COLS += ["P_engines"] + [n for _, n in HR.pace_sels(HR.PACE_ID << 16 | int(os.environ.get("TE") or 1))]            # the pace counters last


# TS_PERF_SYN=1 (with TS_PERF_CSV): each tile engine's syntax FSMs (tile_syntax, blk_syntax, coef_rd perf_st, the
# simulation-only state histograms, read through the hierarchy) over each tile row, as deltas from the row's start, into
# <prefix>syntax.csv (tag, engine, fsm, state, clocks; nonzero only), and one line per engine in the log: what the card
# cannot read (PERF_SYN is one counter for all engines). Written 2026-11-30 for K60-130: on the card a key frame's
# reconstruction is busy 79-92 % of the frame; whether the syntax engines would be the next bound needs each
# engine's own busy time.
PERF_SYN = os.environ.get("TS_PERF_SYN") == "1"
SYN_FSMS = (("tile", "tile_syntax.sv", "t_t"), ("blk", "blk_syntax.sv", "st_t"), ("coef", "coef_rd.sv", "st_t"), ("mvs", "mv_stack.sv", "st_t"))
_syn_names = {}


def syn_enum(fname, tname):
    if (fname, tname) not in _syn_names:
        import re as _re
        src = (Path(__file__).resolve().parent.parent / "rtl" / fname).read_text()
        m = _re.search(r"typedef enum[^{]*\{([^}]*)\}\s*" + tname + r"\s*;", src, _re.S)
        _syn_names[(fname, tname)] = [x.strip() for x in _re.sub(r"//[^\n]*", "", m.group(1)).replace("\n", " ").split(",") if x.strip()]
    return _syn_names[(fname, tname)]


def syn_read(dut):
    """{(engine, fsm, state): clocks since the decoder's reset} for every tile engine."""
    out = {}
    for e in range(int(os.environ.get("TE", "1"))):
        ts = dut.u_dec.u_ts.g_e[e].u_ts
        for fsm, fname, tname in SYN_FSMS:
            inst = {"tile": ts, "blk": ts.u_blk, "coef": ts.u_coef, "mvs": ts.u_blk.u_mvs}[fsm]
            for i, n_ in enumerate(syn_enum(fname, tname)):
                out[(e, fsm, n_)] = int(inst.perf_st[i].value)
                if fsm != "mvs":            # symbols seen in the state (K60-211): fsm "<name>_sym", same state names
                    out[(e, fsm + "_sym", n_)] = int(inst.perf_sym[i].value)
        # mv_stack beside its states (K60-209): mv_mem reads per scan phase, calls by length (16-clock classes)
        mv = ts.u_blk.u_mvs
        for i, n_ in enumerate(syn_enum("mv_stack.sv", "phase_t")):
            out[(e, "mvs_rd", n_)] = int(mv.perf_rd[i].value)
        for i in range(32):
            out[(e, "mvs_len", f"{16 * i:03d}")] = int(mv.perf_len[i].value)
    return out


def syn_write(tag, base, cur, log=True):
    d = {k: cur[k] - base.get(k, 0) for k in cur}
    pth = PERF_CSV + "syntax.csv"
    new = not os.path.exists(pth)
    with open(pth, "a") as fh:
        if new:
            fh.write("tag,engine,fsm,state,clocks\n")
        for (e, fsm, n_), v in sorted(d.items()):
            if v:
                fh.write(f"{tag},{e},{fsm},{n_},{v}\n")
    for e in sorted({k[0] for k in d}) if log else ():
        t = {n_: v for (ee, f_, n_), v in d.items() if ee == e and f_ == "tile"}
        b = {n_: v for (ee, f_, n_), v in d.items() if ee == e and f_ == "blk"}
        tot = sum(t.values()) or 1
        top = sorted(b.items(), key=lambda kv: -kv[1])[:6]
        cocotb.log.info(f"{tag}: engine {e} tile-FSM {tot} clocks: T_IDLE+T_DONE {t.get('T_IDLE', 0) + t.get('T_DONE', 0)}, "
                        f"T_BLK_W {t.get('T_BLK_W', 0)}, T_SB {t.get('T_SB', 0)}; blk S_TX_EMIT {b.get('S_TX_EMIT', 0)}, S_HOLD {b.get('S_HOLD', 0)}; "
                        f"blk top " + ", ".join(f"{n_} {v}" for n_, v in top))


# TS_PERF_SYN_EVERY (default 400000 clocks, 5 ms at the card's 80 MHz): while a tile row runs, a snapshot that often
# into syntax.csv, tagged "<row tag> @<clocks>" (deltas from the row's start, like the row's own line). A 4K key frame
# is one tile row of 16-22 M clocks on the card and 7-11 h of simulation: without snapshots a run that fails or is
# stopped before the row ends leaves nothing (2026-11-30, two 3.2 h runs). tools/syn_engines.py --windows takes the
# differences between successive snapshots. 0 turns them off.
PERF_SYN_EVERY = int(os.environ.get("TS_PERF_SYN_EVERY", "400000"))


async def syn_snapshots(dut, clk, tag, base):
    n = 0
    while True:
        n += 1
        await ClockCycles(clk, PERF_SYN_EVERY)
        syn_write(f"{tag} @{n * PERF_SYN_EVERY}", base, syn_read(dut), log=False)


async def perf_note(ax, tag, nbytes, clocks, decs):
    """What the card reads after a tile row (HostDecoder.perf_note): PERF_SYN, PERF_REC, then the counters."""
    rec = dict(tag=tag, bytes=nbytes, clocks=clocks, syn=await ax.read(HR.R_PERF_SYN), rec=await ax.read(HR.R_PERF_REC))
    rec["recon"] = await read_perf(ax)
    check_perf(rec["recon"], tag, decs)
    return rec


def perf_write(frame_tag, rows_):
    """Append a frame's tile rows and its last reading to the two files (headers on first use)."""
    pt, pr = PERF_CSV + "perf.csv", PERF_CSV + "recon.csv"
    new = not os.path.exists(pt)
    with open(pt, "a") as fh:
        if new:
            fh.write("tag,bytes,tile_clocks,syn_stall_cycles,rec_idle_cycles\n")
        for r_ in rows_:
            fh.write(f"{r_['tag']},{r_['bytes']},{r_['clocks']},{r_['syn']},{r_['rec']}\n")
    new = not os.path.exists(pr)
    with open(pr, "a") as fh:
        if new:
            fh.write("frame," + ",".join(PERF_COLS) + "\n")
        rec = {**rows_[-1]["recon"], **HR.pace_frame([r_["recon"] for r_ in rows_])}
        fh.write(frame_tag + "," + ",".join(str(rec[n_]) for n_ in PERF_COLS) + "\n")
    cocotb.log.info(f"{frame_tag}: perf {rows_[-1]['clocks']} clocks to the last tile done, "
                    f"{sum(v for n_, v in rows_[-1]['recon'].items() if n_.startswith('B_'))} block-FSM clocks -> {pr}")


@cocotb.test()
async def dec_host_inter_vs_model(dut):
    await decode_streams(TH.inside(dut))


BUS = {}                                                     # the memories behind the ports: a soft reset does not reset them


async def decode_streams(dut, reset=True):
    """the whole run, from the reset on (reset False: tb/test_dec_host_warm.py has just given a soft one; the memories go on, with what they still owe)"""
    debug = bool(os.environ.get("TD_DEBUG"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    if os.environ.get("TD_MCTRACE"):
        cocotb.start_soon(TI.mc_trace(dut, dut.u_dec.u_rc))      # the same MC launch trace as test_dec_inter
    if os.environ.get("TD_ARTRACE"):
        cocotb.start_soon(TI.ar_trace(dut))
    if os.environ.get("TD_WINTRACE"):
        cocotb.start_soon(win_trace(dut, dut.u_dec.u_rc, os.environ["TD_WINTRACE"]))
    if os.environ.get("TD_MCTL"):                            # the MC pipeline clock by clock (tools/mc_timeline.py), as in test_dec_inter
        cocotb.start_soon(TI.mc_timeline(dut, dut.u_dec.u_rc, os.environ["TD_MCTL"]))
    if os.environ.get("TD_FBTRACE"):
        _pl = os.environ["TD_FBTRACE"]; cocotb.start_soon(TI.fb_trace(dut, dut.u_dec.u_rc, int(_pl) if _pl.isdigit() else None))
    if os.environ.get("TS_ILA_LOG"):
        cocotb.start_soon(ila_log(dut, os.environ["TS_ILA_LOG"]))
    ax = AxiLite(dut, dut.clk)
    # TS_AXI_STALL: the chance that the memory model holds an address or a beat back for a clock (0.2 as always; 0 is
    # the nearest to the card since rf_ddr_bridge, with TS_AXI_LAT / TS_AXI_OUT for its latency: tools/perf_compare.py)
    mem = BUS["mem"] if not reset else AxiMem(dut, dut.clk, seed=1, stall=float(os.environ.get("TS_AXI_STALL", "0.2")))
    seg_ranges = []                                          # the segment-id areas the loads read, as [first, past the last) addresses
    if MF_SLOW or SEG_SLOW:
        def slow(adr):
            n = MF_SLOW if (MODEL_FS_BASE <= adr < TH.TILE_BASE or (adr >= FLUSH_BASE and (adr - FLUSH_BASE) % FLUSH_STRIDE >= 0x1800_0000)) else 0
            if SEG_SLOW and any(lo <= adr < hi for lo, hi in seg_ranges):
                n = max(n, SEG_SLOW)
            return n
        mem.slow = slow
    tile_buf = TH.TileBuffer(mem)
    # reference fetch's channel; with RCH2=1 (K60-162) the chroma lane's fetch has its own, and TS_AXI_RATE=<beats a
    # clock> puts the controller's rate behind them (tb/axi_mem.py ReadRate)
    global RF_READERS
    RF_READERS = BUS["readers"] if not reset else [mem.reader("m_rf_axi_")] + ([mem.reader("m_rf2_axi_", seed=4)] if int(os.environ.get("RCH2", "0")) else [])
    if reset:
        ReadRate.share(RF_READERS)
    flush_w = BUS["flush"] if not reset else mem.writer("m_rf_axi_")                        # the picture flush's 64-byte write channel (K60-101)
    dram = AxiMem.dram_behind([mem, flush_w] + RF_READERS, dut._log.info)      # TS_DRAM: one DRAM behind them all (K60-272)
    dut.aresetn.value = int(not reset)
    if os.environ.get("TS_XINIT"):                           # the outputs are random until the first clock edge in reset: what is behind the ports waits
        await ClockCycles(dut.clk, 2)
    if reset:
        BUS.update(mem=mem, readers=RF_READERS, flush=flush_w, tasks=[cocotb.start_soon(c) for c in
                   [mem.run(), mem.run_read(), flush_w.run()] + [r_.run_read() for r_ in RF_READERS]])
    await ClockCycles(dut.clk, 4)
    dut.aresetn.value = 1
    os.environ["TS_XINIT_ARMED"] = "1"                       # (tb/xinit_stop.cpp: with TS_XINIT the RTL's checks count from here on)
    await ClockCycles(dut.clk, 2)
    ident = await ax.read(R_ID, expect=0xA71D0001)
    assert ident == 0xA71D0001, f"ID register reads 0x{ident:08x}"
    await TH.ip_windows(ax)
    cfg = await ax.read(R_CFG)
    dut._log.info(f"dec_host ID 0x{ident:08x} CFG 0x{cfg:08x}: FBX {cfg >> 16 & 0x7F} FBY {cfg >> 8 & 0xFF} lanes {cfg >> 4 & 0xF} uram {cfg & 1}")
    stats = dict(frames=0, inter_frames=0, model_only=0, tiles=0, bytes=0, pixels=0, ref_loads=0, stage="lr")
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    warp_needs = {e.partition(":")[0]: [int(v) for v in e.partition(":")[2].split("/")] for e in filter(None, os.environ.get("TS_NEED_WARP", "").split(","))}
    warp_was = [0, 0, 0, 0]
    # generated one-frame streams (tools/gen_stream.py through test_tile_syntax.gen, the format drawn from the seed as
    # test_dec_host did): TS_SEEDS=7,8 with TS_W / TS_H. They came through the whole-picture host test until 2026-11-21.
    gen_raw = {}
    for seed in [int(x) for x in os.environ.get("TS_SEEDS", "").split(",") if x]:
        gw, gh = int(os.environ.get("TS_W", "128")), int(os.environ.get("TS_H", "96"))
        fmt = os.environ.get("TS_FMT") or random.Random(seed * 7).choice(["420", "444", "mono", "422"])
        gd, gargs = TT.gen(seed, gw, gh, fmt)
        gname = f"seed{seed}_{fmt}_bd{gargs['bd']}_{gw}x{gh}.gen"
        gen_raw[gname] = gd
        ivfs.append(gname)
    assert ivfs, "TS_IVF=<stream.obu>[,...] or TS_SEEDS=<n>[,...] is required"
    frames_sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}
    needs = ibc_needs()
    need = features.Need()
    lr_ahead = [0, 0]                                        # restoration records 16 unit rows or more ahead of the one luma's filter looks at, the largest lead

    async def lr_lead():
        u = dut.u_dec
        while True:
            await RisingEdge(u.lr_done)
            while True:
                await ReadOnly()
                if not int(u.lr_done.value):
                    break
                lead = TT.unpack(TT.LR_FIELDS, int(u.lr_rec.value))["unit_row"]
                row = int(u.fc_lrr_row.value) & (1 << TT.SBW) - 1
                lr_ahead[0] += lead - row >= 16; lr_ahead[1] = max(lr_ahead[1], lead - row)
                await RisingEdge(dut.clk)
    if any(x[1] == "lr_ahead" for x in need.needs):
        cocotb.start_soon(lr_lead())
    fs_held, fs_before, hits_before, fold_before, ibc_before, rec_before, ext_before = [0], 0, 0, 0, 0, [0] * 4, 0
    cocotb.start_soon(high_clocks(dut.u_dec.fs_hold, fs_held))
    forks, kids, child = dram_forks(), {}, None
    assert not forks or (dram and set(forks) == frames_sel and os.environ.get("TS_DRAM_FORK_DIR")), "TS_DRAM_FORK wants TS_DRAM, TS_DRAM_FORK_DIR and the same frames in TS_FRAMES"
    fi_global = 0                                            # flush regions are per decoded frame across streams
    for path in ivfs:
        if path in gen_raw:
            d = gen_raw[path]                                # parsed by the generator's wrapper
        else:
            d = op.Decoder()
            with open(path, "rb") as fh:
                raw = fh.read()
            if path.endswith(".obu"):
                d.feed_annexb(raw)
            else:
                d.feed_ivf(raw)
        name = Path(path).name
        ibc = dict.fromkeys(IBC_MARKS, 0)                    # the block copies of this stream's frames that ran on the RTL
        assert not warp_needs or name in warp_needs, f"TS_NEED_WARP says nothing about {name}"
        assert not needs or name in needs, f"TS_NEED_IBC says nothing about {name}"
        seq = sm.SequenceState()
        store = {}                                           # slot -> store_entry
        ts_pool = int(os.environ.get("TS_POOL", "0"))         # N: pictures in a pool of N frame buffers with the host's recycling rule
        slot_areas = {}                                      # slot -> dict(seg=(base, rowb) | None, cdf=base | None)
        def_loaded = set()                                   # the default-rows areas placed in the AXI memory so far
        slot_mem = {}                                        # slot -> (gen, [(base, stride) per plane]) of the model picture loaded at the slot's own address
        rc = os.environ.get("TS_REF_CHECK", "")             # 1: every stream, or the names of those to check
        ref_pics = {} if rc == "1" or name in rc.split(",") else None   # decoded frame -> its picture, against dav1d's at the stream's end
        hdr_iter = iter(d.frame_headers)
        for fi, tile_idx in enumerate(d.frames):
            if frames_sel and fi > max(frames_sel):          # nothing after the last selected frame is compared: stop (as test_dec_inter)
                dut._log.info(f"{name}: frames after {max(frames_sel)} not run (TS_FRAMES)")
                break
            ph = None
            for ph in hdr_iter:
                if ph.show_existing_frame:
                    seq.show_existing(ph)
                    if ph.frame_type == 0 and ph.frame_to_show_map_idx in store:
                        for i in range(8):
                            store[i] = store[ph.frame_to_show_map_idx]
                            if ph.frame_to_show_map_idx in slot_areas:      # its motion field, segment map and CDFs too, as the host does
                                slot_areas[i] = slot_areas[ph.frame_to_show_map_idx]
                    continue
                break
            assert ph is not None and not ph.show_existing_frame, f"{name}: frame {fi} has no parsed header"
            ctx = seq.start_frame(ph)
            th0 = d.tiles[tile_idx[0]][0]
            n_tile_cols = len({d.tiles[ti][0].MiColStart for ti in tile_idx})
            tag = f"{name} frame {fi}"
            dut._log.info(f"{tag}: {th0.FrameWidth}x{th0.FrameHeight} (upscaled {th0.UpscaledWidth}) bd{th0.BitDepth} {'intra' if ph.FrameIsIntra else 'inter'}, "
                          f"refs {list(ph.ref_frame_idx) if not ph.FrameIsIntra else []}, refresh 0x{ph.refresh_frame_flags:02x}, cdef {HR.cdef_on(th0)} sr {th0.use_superres} "
                          f"lr {[t for t in th0.FrameRestorationType[:th0.NumPlanes]]}")
            model_only = (frames_sel and fi not in frames_sel) or not HostDecoder.window_ok(th0, n_tile_cols, sb128=bool(int(os.environ.get("SB128", "0"))), fbx=int(os.environ.get("FBX", "9")), fby=int(os.environ.get("FBY", "9")), te=int(os.environ.get("TE", "1")), tpe=int(os.environ.get("TPE") or 1))
            if fi in forks and not child:
                for spec in forks[fi]:
                    reap(kids, int(os.environ.get("TS_DRAM_FORK_MAX", "3")) - 1, dut._log.info)
                    d_ = f"{os.environ['TS_DRAM_FORK_DIR']}/{fi}-{spec.replace(',', '_').replace('=', '_')}"
                    os.makedirs(d_, exist_ok=True)
                    sys.stdout.flush(), sys.stderr.flush()
                    pid = os.fork()
                    if pid == 0:
                        fd = os.open(d_ + "/log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
                        os.dup2(fd, 1), os.dup2(fd, 2)
                        child, frames_sel = spec, {fi}
                        dram.__init__(spec, dut._log.info)
                        global PERF_CSV
                        PERF_CSV = d_ + "/"
                        if os.environ.get("REF_TRACE") == "1":
                            os.chdir(d_)                     # its rf_trace files (opened at the first request)
                        break
                    kids[pid] = d_
            model_only = model_only or (bool(forks) and not child)
            if model_only and not frames_sel:
                dut._log.info(f"{tag}: outside the window build's limits (sb128 / non-4:2:0 / tile columns): model only")
            # ---- the model decodes the frame (the RTL follows tile by tile unless model_only)
            frame = {"refs": store}
            decs, summaries = [], []
            loaded_cdf = False
            cdf_area = None
            if not model_only:
                if stats["frames"] - 1 not in RD_BERR and not (NO_RST and stats["frames"]):       # (after a frame with failed reads: none, TS_RD_BERR)
                    await HR.soft_reset(ax)
                for r_ in RF_READERS:
                    r_.bad_reads = stats["frames"] in RD_BERR
                fmt16 = th0.BitDepth > 8
                # the card loads the frame's state itself (docs/frame-state.md): the loader reads the primary slot's areas (written by the card in earlier frames)
                prim = slot_areas.get(ph.ref_frame_idx[ph.primary_ref_frame]) if ph.primary_ref_frame != sm.PRIMARY_REF_NONE else None
                seg_ld = prim["seg"] if (ctx.prev_segment_ids is not None and prim and prim.get("seg")) else None
                mf_tab = None
                if ctx.motion_field is not None:
                    mf_tab = HR.mf_table(ph, seq.slots, lambda sl: slot_areas.get(getattr(sl, "slot_index", -1), {}).get("mv"),
                                         lambda a, b: sm.SequenceState.relative_dist(ph, a, b))
                cdf_ld = prim["cdf"] if (ctx.cdfs is not None and prim and prim.get("cdf") is not None) else None
                if ctx.cdfs is None or isinstance(cdf_ld, tuple):
                    # the defaults (no primary slot, or ("defaults", base_q_idx): a slot that kept its frame's starting
                    # defaults): from the default-rows area of their class, as the host does (HostDecoder.decode_frames_inter)
                    q_def = cdf_ld[1] if isinstance(cdf_ld, tuple) else th0.base_q_idx
                    cdf_ld = DEF_BASE + M.default_class(q_def) * HR.DEF_AREA_BYTES
                    if cdf_ld not in def_loaded:
                        mem.load(cdf_ld, HR.fs_pack_cdf(M.default_rows(q_def)))
                        def_loaded.add(cdf_ld)
                    stats["def_ld_frames"] = stats.get("def_ld_frames", 0) + 1
                assert (ctx.prev_segment_ids is None) == (seg_ld is None), f"{tag}: the model has a previous segment map but no slot area holds one"
                assert ctx.cdfs is None or cdf_ld is not None or (prim and isinstance(prim.get("cdf"), tuple)), f"{tag}: the model inherits CDFs but no slot area holds them"
                # the frame's header, the loader's registers and START_LOAD, as the host writes them (HR.load_seq)
                seq_ld = HR.load_seq(th0, seg=seg_ld, cdf_base=cdf_ld, zero_seg=(seg_ld is None and not ph.FrameIsIntra), mf=mf_tab)
                if seg_ld is not None and (seg_ld[0], seg_ld[0] + seg_ld[1] * th0.MiRows) not in seg_ranges:
                    seg_ranges.append((seg_ld[0], seg_ld[0] + seg_ld[1] * th0.MiRows))
                # which way the frame's segment map came: from a slot's area in DDR, as zeros, or not at all
                k_seg = "seg_ld_frames" if seg_ld is not None else ("seg_zero_frames" if not ph.FrameIsIntra else "seg_none_frames")
                stats[k_seg] = stats.get(k_seg, 0) + 1
                clocks = HR.PictureClocks() if CLOCKS else None
                if clocks:
                    truth = ClockTruth(dut)
                    if CLOCKS == "noflush": clocks.BUSY = [b for b in clocks.BUSY if b[0] != HR.R_DMA_STATUS]
                await write_seq(ax, seq_ld[:-1])
                if dram:
                    dram.start()
                t_ld = get_sim_time("ns")
                if clocks: await HR.count_on(ax, clocks.load())
                await ax.write(*seq_ld[-1])
                if clocks: await HR.count_on(ax, clocks.loaded())
                for _ in range(400000):          # a 1080p frame: zero map + CDF rows + motion-field projection ran past 460k cycles (2026-11-02)
                    stv = await ax.read(HR.R_FS_STATUS)
                    if stv & HR.FS_LD_DONE:
                        break
                    await ClockCycles(dut.clk, 20)
                else:
                    raise AssertionError(f"{tag}: the frame-state loader never finished (FS_STATUS 0x{stv:08x})")
                stats["ld_cycles"] = stats.get("ld_cycles", 0) + int((get_sim_time("ns") - t_ld) / CLK_NS)   # the loader group's wait, polled every ~20 cycles
                assert not (stv & HR.FS_LD_ERR), f"{tag}: the frame-state loader reported a read error"
                await ClockCycles(dut.clk, PAUSE)                # the projection goes on, the host does nothing
                if dram:
                    dram.report(f"{tag} state load")
                loaded_cdf = cdf_ld is not None
                stats["ld_frames"] = stats.get("ld_frames", 0) + 1
                if not ph.FrameIsIntra:
                    # the slot table before the frame; references the RTL never flushed go in at a slot address
                    if mf_tab is not None:
                        stats["mf_frames"] = stats.get("mf_frames", 0) + 1
                        # how much the engine really did: sources read (a frame whose table is empty only runs the clear pass)
                        stats["mf_srcs"] = stats.get("mf_srcs", 0) + len(mf_tab["src"])
                        stats["mf_srcs_fwd"] = stats.get("mf_srcs_fwd", 0) + sum(1 for sd in mf_tab["src"] if sd["sign"] > 0)
                    ref_store = {}
                    for i in range(7):
                        slot = ph.ref_frame_idx[i]
                        assert slot in store, f"{tag}: reference {i + 1} points at empty slot {slot}"
                        st = store[slot]
                        if st["mem"] is None:
                            # a picture the RTL never flushed: in the AXI memory at this slot's own address (once per entry per slot;
                            # packed when the build packs 10-bit pictures, as the flush would have left it: TI.load_slot)
                            if slot_mem.get(slot, (None,))[0] != st["gen"]:
                                TI.load_slot(mem, st["hdr"], slot, st["planes"])
                                slot_mem[slot] = (st["gen"], [(TI.SLOT_BASE + slot * TI.SLOT_STRIDE + p * TI.PLANE_STRIDE, stride)
                                                              for p, (w, h, stride) in enumerate(TI.plane_geometry(st["hdr"], st["planes"]))])
                                stats["ref_loads"] += 1
                            planes_at = slot_mem[slot][1]
                        else:
                            planes_at = st["mem"]
                        ref_store[slot] = dict(planes=planes_at, upscaled_width=st["upscaled_width"], frame_height=st["frame_height"])
                    await write_seq(ax, HR.ref_seq(ph, ref_store, fmt16, pk10=HR.packed(th0)))
                    stats["inter_frames"] += 1
                elif ctx.prev_segment_ids is not None or True:
                    pass                                     # intra frames read neither band
                if ts_pool:
                    # the host's frame-buffer pool and recycling rule (HR.pool_target: a buffer stays live while any slot
                    # names a picture or state areas in it), so a buffer reused too early fails here, not on the card
                    flush_base = HR.pool_target(FLUSH_BASE, FLUSH_STRIDE, ts_pool, store, slot_areas.values(), tag)
                else:
                    flush_base = FLUSH_BASE + fi_global * FLUSH_STRIDE
                # the frame-state sideband areas (docs/frame-state.md) in the frame's own region, past any picture
                fs_seq, fsL = HR.fs_regs(th0, flush_base + 0x1800_0000, enable=not FS_OFF)
                fs_last = fsL["seg_base"] + fsL["seg_rowb"] * th0.MiRows - 1      # the last byte of the last segment-id line
                fs_bad = os.environ.get("TS_FS_BERR") == str(stats["frames"])
                pic_bad = os.environ.get("TS_PIC_BERR") == str(stats["frames"])
                flush_w.bad_write = flush_base if pic_bad else None
                stats["pic_bad"] = stats.get("pic_bad", 0) + pic_bad
                mem.bad_write, bad0 = (fs_last if fs_bad else None), mem.bad_writes
                sv_bad = os.environ.get("TS_SV_BERR") == str(stats["frames"])
                await write_seq(ax, fs_seq)
                if "TS_SV_BERR" in os.environ:
                    await err_seq(ax, stats, "before start")
                waits0 = engine_waits(dut)
                if dram:
                    dram.start()
                await TH.pipe_start(ax, th0, n_tile_cols, flush_base, mem, clear=False, visible=not th0.allow_intrabc, clocks=clocks)
                if "TS_SV_BERR" in os.environ:
                    await err_seq(ax, stats, "after start")
            rows = False if loaded_cdf else (M.rows_of(ctx.cdfs) if ctx.cdfs is not None else None)   # False: the loader wrote them
            cdf_area = flush_base + 0x1C00_0000 if not model_only else None      # this frame's saved CDF rows
            pending_k = []
            pending = []                                      # the tiles of a tile row go to the engines together
            perf_rows = []                                    # TS_PERF_CSV: the card's reading after each tile row

            async def tile_row(rows_, tag_):
                t_row = get_sim_time("ns")
                syn0 = syn_read(dut) if (PERF_CSV and PERF_SYN) else None
                snap = cocotb.start_soon(syn_snapshots(dut, ax.clk, tag_, syn0)) if (syn0 is not None and PERF_SYN_EVERY > 0) else None
                try:
                    lanes = await TH.run_tile_row(ax, tile_buf, rows_, tag_, stats, rows=rows, clocks=clocks if not model_only else None)
                finally:
                    if snap is not None:
                        snap.cancel()
                if PERF_CSV:
                    perf_rows.append(await perf_note(ax, tag_, sum(len(dd_) for _, _, dd_ in rows_), int((get_sim_time("ns") - t_row) / CLK_NS),
                                                     [dd_ for dd_ in decs if dd_.h.MiRowStart <= rows_[0][0].MiRowStart]))
                    if syn0 is not None:
                        syn_write(tag_, syn0, syn_read(dut))
                return lanes
            for k, ti in enumerate(tile_idx):
                th, data = d.tiles[ti]
                dec = TD.RecFrame(th, data, frame, ctx=ctx)
                dec.decode_tile()
                decs.append(dec)
                summaries.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
                if not model_only:
                    if pending and th.MiRowStart != pending[0][0].MiRowStart:
                        lanes = await tile_row(pending, f"{tag} tile row {pending[0][0].MiRowStart}")
                        if ph.context_update_tile_id in pending_k and not getattr(ph, "disable_frame_end_update_cdf", 0):
                            if clocks: await HR.count_on(ax, clocks.resume())
                            await cdf_save(ax, dut, cdf_area, lanes[pending_k.index(ph.context_update_tile_id)], tag, stats, mem=mem if sv_bad else None, clocks=clocks)
                            if clocks: await HR.count_on(ax, clocks.pause())
                        pending, pending_k = [], []
                    pending.append((th, dec, data)); pending_k.append(k)
                    if k == len(tile_idx) - 1:
                        lanes = await tile_row(pending, f"{tag} tile row {pending[0][0].MiRowStart}")
                        if os.environ.get("TS_RB") == "1" and len(pending) == 1 and stats.get("rb_checks", 0) < 2 and not th.disable_cdf_update:
                            await TH.check_cdf_readback(ax, dec, f"{tag} tile {k}", stats)      # the working store through DEF_ADDR bit 31
                        if ph.context_update_tile_id in pending_k and not getattr(ph, "disable_frame_end_update_cdf", 0):
                            await cdf_save(ax, dut, cdf_area, lanes[pending_k.index(ph.context_update_tile_id)], tag, stats, mem=mem if sv_bad else None, clocks=clocks)
                        pending, pending_k = [], []
            # ---- the in-loop filters: the sequencer runs them, the model follows (LF in place: frame["planes"] = deblocked)
            pre = [[row[:] for row in p_] for p_ in frame["planes"]] if not model_only else None
            t_mf = time.monotonic()                       # pure-Python LF/CDEF/SR/LR: minutes at 1080p, hours with LR on every plane
            planes = TH.model_filters(th0, decs, frame["planes"])
            dut._log.info(f"{tag}: model filters done in {time.monotonic() - t_mf:.0f} s (simulated time stood still)")
            layout = None
            if not model_only:
                if clocks:
                    await HR.count_on(ax, clocks.end())
                    await truth.check(ax, clocks, tag, stats)
                await TH.pipe_finish(ax, tag)
                for _ in range(100000):
                    if not int(dut.awake.value):
                        break
                    await ClockCycles(dut.clk, 1)
                await ClockCycles(dut.clk, PAUSE)
                if dram:
                    dram.report(f"{tag} frame")
                hold_fc = sim_only(dut, "rate_hold_fc", lambda: int(dut.u_dec.rate_hold_fc.value))              # before the next frame start clears it
                layout = await flush_compare(ax, mem, th0, flush_base, planes, tag, stats, pic_bad=pic_bad, pre=pre, deblocked=frame["planes"],
                                             blocks=[b for dd in decs for b in dd.blocks], visible=not th0.allow_intrabc)
                if "TS_NEED_RING" in os.environ:
                    both = int(dut.u_dec.g_fb2_ring.u_fb2.n_both.value)
                    print(f"TS_NEED_RING: {tag}: {both - stats.get('ring_both', 0)} clocks with a read and a write, super-resolution {th0.use_superres}, {th0.TileCols} tile columns", flush=True)
                    stats["ring_both"] = both
                if "TS_FLUSH_SLOW" in os.environ:
                    refused, held = int(dut.fl_rd_stalls.value), flush_w.holds - stats.get("w_held", 0)
                    stats["w_held"] = flush_w.holds
                    print(f"TS_FLUSH_SLOW: {tag} bd{th0.BitDepth}: chain held by fb2's ring {hold_fc} clocks, reads of the flush refused {refused} clocks, write beats held {held} times", flush=True)
                    assert hold_fc > 1000 and refused > 1000 and held > 100, f"TS_FLUSH_SLOW: {tag}: the ring was never full, or no read was refused"
                    stats["slow_frames"] = stats.get("slow_frames", 0) + 1
                fi_global += 1
                stats["frames"] += 1
                need.add(name, th0, decs)
                sb4 = 32 if th0.use_128x128_superblock else 16
                n_sb = sum(-(-(x.h.MiRowEnd - x.h.MiRowStart) // sb4) * -(-(x.h.MiColEnd - x.h.MiColStart) // sb4) for x in decs)
                in_sb, in_hold = (a - b for a, b in zip(engine_waits(dut), waits0))
                need.note(name, "wait_band", in_sb - n_sb); need.note(name, "wait_palslot", in_hold - sum(any(b["pal"]) for x in decs for b in x.blocks))
                need.note(name, "lr_ahead", lr_ahead[0]); lr_ahead[0] = 0
                need.note(name, "wait_state", fs_held[0] - fs_before); fs_before = fs_held[0]
                need.note(name, "cache_hits", AxiMem.cache_hits - hits_before); hits_before = AxiMem.cache_hits
                need.note(name, "fold_hits", AxiMem.fold_hits - fold_before); fold_before = AxiMem.fold_hits
                rec_now = sim_only(dut, "kx", lambda: rec_counts(dut), [0] * 4)
                for k, a, b in zip(("rec_x1", "rec_x2", "rec_x3", "rec_x4"), rec_now, rec_before):
                    need.note(name, k, a - b)
                rec_before = rec_now
                ext_n = sum(int(x.value) for x in dut.u_dec.u_ts.u_pace.ext_n)      # the card's counter P_ext<e>
                need.note(name, "rec_full", ext_n - (ext_before if NO_RST else 0)); ext_before = ext_n
                w_ibc = sim_only(dut, "ib_st", lambda: int(dut.u_dec.u_rc.ib_st[8].value))
                need.note(name, "wait_ibc", w_ibc - (ibc_before if NO_RST else 0)); ibc_before = w_ibc
                ibc_census(decs, ibc)                        # flush_compare has read ERR as 0 behind them
                if PERF_CSV:
                    perf_write(tag, perf_rows)
                dut._log.info(f"{tag}: identical ({len(tile_idx)} tiles, {th0.UpscaledWidth}x{th0.FrameHeight} bd{th0.BitDepth}, "
                              f"{'inter' if not ph.FrameIsIntra else 'intra'}, {sum(1 for dd in decs for b in dd.blocks if b.get('inter'))} inter blocks)")
            else:
                stats["model_only"] += 1
            # ---- the frame becomes a reference (model picture + where the flush put it)
            seq.end_frame(ph, summaries, frame_cdfs=ctx.cdfs)
            for i in range(8):                                # the slots know their index (the projection table looks areas up by it)
                seq.slots[i].slot_index = i
            seg_kept = False
            if not model_only and ph.refresh_frame_flags:
                # the card's frame-state sideband against the model's saved motion field and segmentation map (7.19 / 7.20)
                for _ in range(int(os.environ.get("TS_FS_POLLS", "2000"))):
                    fst = await ax.read(HR.R_FS_STATUS)
                    if not fst & HR.FS_BUSY:
                        break
                    await ClockCycles(dut.clk, int(os.environ.get("TS_FS_POLL", "50")))
                else:
                    raise AssertionError(f"{tag}: the frame-state sideband DMA never went idle")
                assert bool(fst & HR.FS_WR_ERR) == fs_bad and mem.bad_writes - bad0 == fs_bad + sv_bad, \
                    f"{tag}: FS_STATUS 0x{fst:08x} after {mem.bad_writes - bad0} writes answered with an error (sideband {fs_bad}, CDF save {sv_bad})"
                err = await ax.read(HR.R_ERR)
                assert err & ~((1 << 9 if "TS_SV_BERR" in os.environ else 0) | (0x10 if RD_BERR else 0)) == (fs_bad << 8 | pic_bad << 7), f"{tag}: ERR 0x{err:x}, bad sideband write: {fs_bad}, picture write: {pic_bad}"
                stats["fs_bad"] = stats.get("fs_bad", 0) + fs_bad
                if FS_OFF:
                    n_wr = sum(1 for a_ in range(fsL["mv_base"], fs_last + 1) if a_ in mem.mem)
                    assert n_wr == 0 and fst >> 16 & 0xFF == 0, f"{tag}: sideband disabled, {n_wr} bytes written, FS_STATUS 0x{fst:08x}"
                    stats["fs_off"] = stats.get("fs_off", 0) + 1
                saved = seq.slots[next(i for i in range(8) if (ph.refresh_frame_flags >> i) & 1)]
                c_refs, c_mvs = HR.fs_unpack_mv(th0, mem.read(fsL["mv_base"], fsL["mv_bytes"]), fsL["mv_rowb"])
                bad = []
                for y8 in range(0 if FS_OFF else th0.MiRows >> 1):
                    for x8 in range(th0.MiCols >> 1):
                        mr = saved.ref_frames[2 * y8 + 1][2 * x8 + 1]
                        mm = saved.mvs[2 * y8 + 1][2 * x8 + 1] if mr > 0 else (0, 0)
                        cr, cm = c_refs[y8][x8], c_mvs[y8][x8]
                        if (cr != (mr if mr > 0 else 0)) or (cr and tuple(cm) != tuple(mm)):
                            bad.append((y8, x8, (cr, cm), (mr, mm)))
                assert not bad, f"{tag}: {len(bad)} MV sideband cells differ (y8, x8, card, model): {bad[:6]}"
                # a map kept verbatim is the primary slot's area only when that slot's frame has this frame's size (seg_ld carries that check); otherwise
                # the map is zeros and stands in this frame's own area, as in HostDecoder.decode_frames_inter (BUG-109)
                seg_kept = bool(getattr(ph, "segmentation_enabled", 0) and not getattr(ph, "segmentation_update_map", 1) and prim and seg_ld is not None)
                if not FS_OFF and not seg_kept:
                    c_seg = HR.fs_unpack_seg(th0, mem.read(fsL["seg_base"], fsL["seg_bytes"]), fsL["seg_rowb"])
                    badseg = [(r, c, c_seg[r][c], saved.segment_ids[r][c]) for r in range(th0.MiRows) for c in range(th0.MiCols)
                              if c_seg[r][c] != saved.segment_ids[r][c]]
                    assert not badseg, f"{tag}: {len(badseg)} segment-id sideband cells differ (row, col, card, model): {badseg[:6]}"
                stats["fs_frames"] = stats.get("fs_frames", 0) + 1
                if saved.cdfs is not None and not getattr(ph, "disable_frame_end_update_cdf", 0):
                    c_cdf = mem.read(cdf_area, HR.CDF_AREA_BYTES)
                    m_cdf = HR.fs_pack_cdf(M.rows_of(saved.cdfs))
                    badrows = [i for i in range(M.ROWS) if c_cdf[32 * i: 32 * i + 32] != m_cdf[32 * i: 32 * i + 32]]
                    stats["cdf_area_frames"] = stats.get("cdf_area_frames", 0) + 1
                    i = badrows[0] if badrows else 0
                    assert not badrows, (f"{tag}: saved CDF area: {len(badrows)} of {M.ROWS} rows differ from the model's saved rows; first row {i}: "
                                         f"card {int.from_bytes(c_cdf[32 * i: 32 * i + 32], 'little'):062x} model {int.from_bytes(m_cdf[32 * i: 32 * i + 32], 'little'):062x}")
            # the final picture is the reference, as the flush left it: planes comes from model_filters, already upscaled (7.16).
            # Until 2026-12-24 it went through TI.ref_planes_of, which upscales unless TS_STAGE=lr; nobody sets that here, so the
            # model predicted from a super-res picture upscaled twice and the RTL, which was right, failed (BUG-72, test8776)
            planes_ref = planes
            if ref_pics is not None:
                assert not model_only or frames_sel and fi not in frames_sel, f"{tag}: TS_REF_CHECK, and this frame never ran on the RTL"
                if not model_only: ref_pics[fi] = ref_check.packed(th0, planes)      # the RTL's picture was found identical to it above
            entry = store_entry(th0, ph, planes_ref, None if os.environ.get("TS_REFS_FROM_MODEL") == "1" else layout, fi)
            if not model_only:
                # the slot's areas for later frames (7.20): the map is this frame's unless it kept the previous one verbatim;
                # the CDF rows are the saved ones unless the frame-end update was disabled (then the ones it started with)
                primA = slot_areas.get(ph.ref_frame_idx[ph.primary_ref_frame]) if ph.primary_ref_frame != sm.PRIMARY_REF_NONE else None
                seg_a = seg_ld if seg_kept else (fsL["seg_base"], fsL["seg_rowb"])
                cdf_a = ((primA["cdf"] if primA else ("defaults", th0.base_q_idx)) if getattr(ph, "disable_frame_end_update_cdf", 0) else cdf_area)
                areas = dict(seg=seg_a, cdf=cdf_a, mv=(fsL["mv_base"], fsL["mv_rowb"]))
            if model_only and ph.refresh_frame_flags:
                # the frame never ran on the RTL: what the card would have left in its areas comes from the model
                saved = seq.slots[next(i for i in range(8) if (ph.refresh_frame_flags >> i) & 1)]
                mL = HR.fs_layout(th0, MODEL_FS_BASE + fi * MODEL_FS_STRIDE)
                assert mL["total"] <= MODEL_FS_STRIDE, f"{tag}: the state areas ({mL['total']} bytes) do not fit the model region's stride"
                mem.load(mL["mv_base"], HR.fs_pack_mv(th0, saved.ref_frames, saved.mvs, mL["mv_rowb"]))
                mem.load(mL["seg_base"], HR.fs_pack_seg(th0, saved.segment_ids, mL["seg_rowb"]))
                cdf_m = None
                if saved.cdfs is not None:
                    mem.load(mL["cdf_base"], HR.fs_pack_cdf(M.rows_of(saved.cdfs)))
                    cdf_m = mL["cdf_base"]
                areas = dict(seg=(mL["seg_base"], mL["seg_rowb"]), cdf=cdf_m, mv=(mL["mv_base"], mL["mv_rowb"]))
                stats["model_state_frames"] = stats.get("model_state_frames", 0) + 1
            for i in range(8):
                if (ph.refresh_frame_flags >> i) & 1:
                    store[i] = entry
                    if not model_only or ph.refresh_frame_flags:
                        slot_areas[i] = areas
            if debug:
                dut._log.info(f"{tag}: picture {len(planes_ref[0][0])}x{len(planes_ref[0])} -> slots {[i for i in range(8) if (ph.refresh_frame_flags >> i) & 1]}"
                              f"{' at ' + hex(layout[0][0]) if layout else ' (model only)'}")
            if os.environ.get("TS_PERF_RECON") == "1" and not model_only:
                pf = await read_perf(ax)
                check_perf(pf, tag, decs)
                stats["perf_frames"] = stats.get("perf_frames", 0) + 1
                stats["hold_clocks"] = stats.get("hold_clocks", 0) + pf["H_superblocks"] + pf["H_row_store"]
                stats["sb_hold_clocks"] = stats.get("sb_hold_clocks", 0) + pf["H_superblocks"]
                stats["late_clocks"] = stats.get("late_clocks", 0) + pf["P_late"]
                need.note(name, "late", pf["P_late"])
                stats["perf_mc_frames"] = stats.get("perf_mc_frames", 0) + (1 if pf["B_MC_STRIP2"] else 0)
                if debug or os.environ.get("TS_PERF_PRINT") == "1":
                    dut._log.info(f"{tag}: perf " + ", ".join(f"{n} {v}" for n, v in pf.items() if v and n[:2] in ("M_", "W_", "T_")) + f", B_MC_FETCH {pf['B_MC_FETCH']}, B_IDLE {pf['B_IDLE']}")
            del decs
        for m, v in ibc.items():
            stats[f"ibc_{m}"] = stats.get(f"ibc_{m}", 0) + v
        if warp_needs:
            wn = [int(dut.u_dec.u_rc.warp_n[i].value) for i in range(4)]; got = [q - p for p, q in zip(warp_was, wn)]; warp_was = wn
            dut._log.info(f"{name}: warped strips {got[0]}, of units over 32: 64x64 {got[1]}, cut to 32x32 {got[2]}; global set-ups {got[3]}; needed {warp_needs[name]}")
            assert all(g >= n for g, n in zip(got[1:], warp_needs[name], strict=True)), f"TS_NEED_WARP: {name} brought {got[1]} strips of 64x64, {got[2]} cut to 32x32 and {got[3]} global set-ups, needed {warp_needs[name]}"
        if needs:
            dut._log.info(f"{name}: block copies on the RTL {ibc}, needed {needs[name]}")
            missing = [m for m in needs[name] if not ibc[m]]
            assert not missing, f"TS_NEED_IBC: {name} brought no block copy of the kind {missing}: {ibc}"
        if ref_pics is not None and frames_sel:                  # the frames the RTL ran, each at its place among dav1d's pictures
            own = [h for h in d.frame_headers if not h.show_existing_frame]
            what = ref_check.check_some(path, d.shown_frames(), ref_pics, {i: ref_check.size(h) for i, h in enumerate(own)}); stats["ref_frames"] = stats.get("ref_frames", 0) + len(what)
            dut._log.info(f"{name}: frames {what} of the RTL identical to dav1d's pictures")
        elif ref_pics is not None:
            what = ref_check.check(path, d.shown_frames(), ref_pics); stats["ref_streams"] = stats.get("ref_streams", 0) + 1
            dut._log.info(f"{name}: {len(d.shown_frames())} pictures identical to {what}")
    assert not mem.errors, f"AXI errors: {mem.errors[:4]}"
    await TH.ip_windows_end(ax)
    # TS_LATE_MIN=n: with a slow memory behind the tiles' bytes (TS_TILE_LAT) the pace counters must read n late clocks a tile
    assert "TS_LATE_MIN" not in os.environ or stats["late_clocks"] > int(os.environ["TS_LATE_MIN"]) * stats["tiles"], f"late tile bytes, and the pace counters read {stats.get('late_clocks')} clocks late over {stats['tiles']} tiles"
    assert "TS_PIC_BERR" not in os.environ or (stats.get("pic_bad") == 1 and flush_w.bad_writes == 1), "TS_PIC_BERR: no picture write was answered with an error"
    assert "TS_FLUSH_SLOW" not in os.environ or stats.get("slow_frames"), "TS_FLUSH_SLOW: no frame was decoded here"
    if "TS_NEED_RING" in os.environ:
        ring = {k: int(getattr(dut.u_dec.g_fb2_ring.u_fb2, k).value) for k in ("n_rd", "n_wr", "n_both", "n_plane")}
        dut._log.info(f"TS_NEED_RING: clocks with a read {ring['n_rd']}, a write {ring['n_wr']}, both {ring['n_both']}, both in one plane {ring['n_plane']}")
        assert ring["n_both"] >= int(os.environ["TS_NEED_RING"]), f"TS_NEED_RING: only {ring['n_both']} clocks in which the ring of the final picture was read and written"
    assert os.environ.get("TS_NEED_HOLD") != "2" or stats.get("sb_hold_clocks"), "TS_NEED_HOLD=2: no superblock waited for a place in the mode-info stores"
    assert os.environ.get("TS_NEED_HOLD") != "1" or stats.get("hold_clocks"), "TS_NEED_HOLD: no superblock was held by the window, the count of their events shows nothing"
    assert not RD_BERR or (stats["rd_wrong"] == 0 and len(stats["rd_err"]) > max(RD_BERR) + 1), f"TS_RD_BERR {RD_BERR}: ERR at the frames' ends {stats['rd_err']}"
    assert "TS_SV_BERR" not in os.environ or (stats.get("sv_bad") == 1 and len(stats["err_seq"]) == 4), f"TS_SV_BERR: no failed save followed by a frame: {stats.get('err_seq')}"
    assert "TS_FS_BERR" not in os.environ or stats.get("fs_bad") == 1, "TS_FS_BERR: no frame of that number was decoded here"
    if forks and not child:
        reap(kids, 0, dut._log.info)
        assert not reap.bad, f"TS_DRAM_FORK: failed: {reap.bad}"
        return
    # a run in which no frame reached the RTL is not a pass (2026-11-19: a two-tile-column clip on a TE=1 build
    # reported OK with frames 0, model_only 9)
    assert stats["frames"] > 0, f"no frame was decoded by the RTL ({stats['model_only']} model only): the build does not take these streams"
    need.close(dut._log.info)
    # the 64-byte read channels as the memory model saw them (K60-162): beats and reads a channel, clocks a beat waited
    # for the controller's rate (TS_AXI_RATE; 0 with one channel and a rate of 1 or more)
    dut._log.info("[rch] " + "; ".join(f"{r_.p} reads {r_.read_bursts} beats {r_.read_beats} rate_waits {r_.rate_waits}" for r_ in RF_READERS)
                  + f"; TS_AXI_RATE {os.environ.get('TS_AXI_RATE', 'none')} RCH2 {os.environ.get('RCH2', '0')} PK10 {os.environ.get('PK10', '0')}")
    if hasattr(dut.u_dec, "bk_waits"):                       # K60-257 B: chain and reconstruction in one bank of the row store
        stats["chain_gave_way"] = int(dut.u_dec.bk_waits.value)
    if dram:                                                 # OK_NEED of a suite with TS_DRAM: the reads met a cache, a memory with latency, and refreshes
        n = dram.totals()
        stats.update({k: n[k] for k in ("dram_refreshes", "dram_opened", "dram_served")}, cache_hits=AxiMem.cache_hits, cache_misses=n["ref_lines"], ref_latency=n["ref_clocks"] // max(1, n["ref_reads"]))
    if os.environ.get("TS_AXI_AW"):
        stats["aw_late"] = AxiMem.aw_late                    # write addresses the memory took only after it had seen their data
    dut._log.info(f"OK: {stats}")
    if child:
        dut._log.info(f"[fork] OK {child}")
        sys.stdout.flush(), sys.stderr.flush()
        os._exit(0)
