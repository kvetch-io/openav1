"""Helpers for the decoder behind its AXI-Lite host interface (rtl/dec_host.sv) under cocotb, used by
tb/test_dec_host_inter.py: a frame under the frame sequencer with the row flush (pipe_start / pipe_finish), the tile
registers and bytes (TileBuffer, run_tile_row), the model's in-loop filters (model_filters) and the CDF read-back check.
Until 2026-11-21 this file was test_dec_host.py and also held the whole-picture test that read pictures back through
HADDR / HDATA and the DMA engine's software mode; the card only ever used the row flush.
"""
import copy
import os
import random
import sys
from pathlib import Path
import cocotb
from cocotb.triggers import ClockCycles
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import cdf_map as M                     # noqa: E402
import lf_model as lfm                  # noqa: E402
import filter_chain_model as fcm       # noqa: E402
import cdef_model as cdm                # noqa: E402
import lr_model as lrm                  # noqa: E402
import superres_model as srm            # noqa: E402
import test_dec_top as TD               # noqa: E402
import test_tile_syntax as TT           # noqa: E402
import xcheck_frame as xf               # noqa: E402



class Inside:
    """dec_host behind the top rtl/openav1_ip.sv (TS_IP, K60-315), for a bench written for dec_host: the ports are the top's, all else is dec_host's"""
    def __init__(self, top):
        self._top = top

    def __getattr__(self, n):
        outside = n in ("clk", "aresetn", "irq", "idle", "dbg_read_en") or n.startswith(("s_axi_", "m_axi_", "m_rf_axi_", "m_rf2_axi_", "_"))
        return getattr(self._top if outside else self._top.u_host, n)


def inside(dut):
    """the dut a bench of dec_host works on, with and without the top around it"""
    if not os.environ.get("TS_IP"):
        return dut
    dut.iso_n.value = 1; dut.test_mode.value = 0
    return Inside(dut)


async def ip_windows(ax):
    """TS_IP=win: the top's windows round all the bench's memory: reads to the end of the tiles' bytes, writes only below them; locked.
    TS_IP=hit: the write window is one page nobody writes to, so that no picture reaches the memory"""
    if os.environ.get("TS_IP") not in ("win", "hit"):
        return
    wr = (0, (TILE_BASE >> 12) - 1) if os.environ["TS_IP"] == "win" else (0xFFFFFFF, 0xFFFFFFF)
    for i, v in enumerate((0, (TILE_END >> 12) - 1, *wr, 7)):
        await ax.write(0x1000 + 4 * i, v)
        assert await ax.read(0x1000 + 4 * i) == v, f"window register {i}"


async def ip_windows_end(ax):
    if os.environ.get("TS_IP") not in ("win", "hit"):
        return
    err = await ax.read(0x1014)
    ax.dut._log.info(f"[ip] WIN_ERR {err:02b}, behind the windows of TS_IP={os.environ['TS_IP']}")
    assert err == (0 if os.environ["TS_IP"] == "win" else 2), f"WIN_ERR {err:02b}"


def decoders(dut):
    """dec_host's dec_top, and in a build with GATE_TWIN=1 the one beside it on the clock that never stops: what a bench deposits goes into both"""
    return [dut.u_dec] + ([dut.u_twin] if hasattr(dut, "u_twin") else [])


async def pipe_start(ax, hdr, n_tile_cols, base=None, mem=None, clear=True, visible=True, clocks=None):
    """Pipelined frame under the frame sequencer; the flush target (base) and auto-flush are programmed first.
    clear=False keeps the AXI memory's contents (inter streams: earlier frames' pictures are the references)."""
    seq, layout, total = dma_regs(hdr, base, visible=visible)            # intrabc frames flush the whole decoded (MI) area
    st = await ax.read(R_DMA_STATUS)
    ax.dut._log.info(f"pipe_start: DMA_STATUS 0x{st:08x} before the frame; {len(seq)} plane register writes")
    for a, v in seq:
        await ax.write(a, (v | DMA_CFG_AUTO) if a == R_DMA_CFG else v)
    if clear:
        mem.mem.clear()
    await write_wide(ax, R_LH, TT.pack(HR.LF_FIELDS, HR.lf_vals(hdr)), LH_WORDS)
    if hdr.enable_cdef and not hdr.CodedLossless and not hdr.allow_intrabc:        # the CDEF header: the sequencer starts CDEF itself
        await write_wide(ax, HR.R_CH, TT.pack(HR.CDEF_FIELDS, HR.cdef_vals(hdr)), HR.CH_WORDS)
    await ax.write(R_CTRL, CTRL_PIPE | (n_tile_cols << 16))
    if clocks: await HR.count_on(ax, clocks.start())
    await ax.write(R_START, START_FRAME)
    if clocks: await HR.count_on(ax, clocks.started())
    ax.dut._log.info("pipe_start: frame started")


def model_filters(hdr0, decs, planes):
    """The model's in-loop filters after the tiles: deblocking in place, CDEF, the super-resolution upscale of both
    LR inputs, loop restoration. Returns the planes the RTL's final buffer holds."""
    state = xf.FrameState(hdr0)
    for _d in decs:
        state.add(_d)
    pre_chain = copy.deepcopy(planes) if fcm.ENABLED else None
    lfm.LoopFilter(hdr0, state, planes).apply()
    deblocked = planes
    deblocked_chain = planes; cdef_chain = None; final_chain = None
    cdef_on = hdr0.enable_cdef and not hdr0.CodedLossless and not hdr0.allow_intrabc
    if cdef_on:
        planes = cdm.Cdef(hdr0, state, planes).apply()
        cdef_chain = planes
    if hdr0.use_superres:
        deblocked = srm.upscale(hdr0, deblocked)
        planes = srm.upscale(hdr0, planes) if cdef_on else deblocked
    if any(t != 0 for t in hdr0.FrameRestorationType[:hdr0.NumPlanes]):
        planes_cdef = planes if cdef_on else [[row[:] for row in p] for p in planes]
        planes = lrm.LoopRestoration(hdr0, state, deblocked, planes_cdef).apply()
        final_chain = planes
    if fcm.ENABLED:
        fcm.check_frame(hdr0, state, pre_chain, deblocked_chain, cdef_chain, final_chain, "dec_host")
    return planes


async def pipe_finish(ax, tag):
    await ax.poll(R_STATUS, ST_FRAME_DONE, ST_FRAME_DONE, 120_000_000, tag, stop=ST_UNSUP)
    await ax.write(R_CTRL, 0)

import host_regs as HR                   # noqa: E402
from host_regs import (R_CTRL, R_START, R_STATUS, R_DEF_ADDR, R_DEF, R_HDR, R_RH, R_LH,   # noqa: E402
                       ST_TILE_DONE, ST_UNSUP, START_TILE, HDR_WORDS, RH_WORDS, LH_WORDS, words, dma_regs, R_DMA_STATUS,
                       START_FRAME, ST_FRAME_DONE, CTRL_PIPE, DMA_CFG_AUTO, R_DMA_CFG)
if os.environ.get("TS_RD_BERR"):       # frames with failed reference reads: STATUS bit 2 comes up, by intention, and is judged at the end
    ST_UNSUP = 0



async def write_wide(ax, base, v, nwords):
    for i, w in enumerate(words(v, nwords)):
        await ax.write(base + 4 * i, w)


TILE_BASE, TILE_END = 0xE0_0000_0000, 0xF0_0000_0000


class TileBuffer:
    """The host's buffer for the tiles' bytes in DRAM, the same one for every tile row: each tile at any byte address, junk around
    it. It is given back as soon as STATUS says so (tile row done, no reads owed): the memory must owe nothing then, and the bytes are
    overwritten with junk at once. TS_TILE_LAT=n: a read from it is answered n clocks later than others (a slow memory; the
    pace counters must see it, TS_LATE_MIN); TS_TILE_LAT=n:b: only a read of one of the last b bytes of a tile, so that the engines run dry
    up to the tile's end and the rest costs no simulated time."""
    def __init__(self, mem):
        self.mem, self.rng, self.lo, self.hi, self.rows = mem, random.Random(121), TILE_BASE, TILE_BASE, 0
        lat, _, last = os.environ.get("TS_TILE_LAT", "0").partition(":")
        lat, last, other = int(lat), int(last or 0), getattr(mem, "slow", None)
        self.late = []                                       # (from, to): reads that begin there are late
        if lat:
            here = (lambda a: any(p <= a < q for p, q in self.late)) if last else lambda a: TILE_BASE <= a < TILE_END
            mem.slow = lambda a: (lat if here(a) else 0) + (other(a) if other else 0)
        self.last = last

    def put(self, datas):
        """The tiles of a row; returns their (address, length)."""
        self.free()
        a, spans = TILE_BASE + self.rng.randrange(4096), []
        for d in datas:
            a += self.rng.randrange(24)
            spans.append((a, len(d))); a += len(d)
        self.late = [(max(p, p + n - self.last) & ~63, p + n) for p, n in spans if n]
        self.lo, self.hi = TILE_BASE, a + 64
        self.junk()
        for (at, _), d in zip(spans, datas):
            self.mem.mem.put(at, d)
        return spans

    def junk(self):
        self.mem.mem.put(self.lo, self.rng.randbytes(self.hi - self.lo))

    def free(self):
        """The host may write here again: nothing of it may still be read."""
        n = self.mem.reads_owed(TILE_BASE, TILE_END)
        assert not n, f"STATUS bit 5 is 0 and the memory still owes {n} bursts of tile bytes"

    def give_back(self):
        self.free(); self.junk(); self.rows += 1


async def run_tile_row(ax, buf, tiles, tag, stats, rows=None, clocks=None):
    """The tiles of one tile row ([(th, dec, data), ...] in column order) through the tile engines at once
    (rtl/tile_engines.sv, HostDecoder.run_tile_row): the bytes into DRAM (buf: TileBuffer), headers once, the lanes' columns, order and mask
    and their tiles' addresses and lengths, the CDF rows broadcast (rows: default those of the tile's base_q_idx; inter streams pass the
    inherited frame CDFs, tb/seq_model.py; False: the loader wrote them), one start, tile done. Returns each tile's lane."""
    te, tpe = (int(os.environ.get(k) or 1) for k in ("TE", "TPE"))    # the build's, as tb/runner.py passes them on (a host reads CFG)
    spans = buf.put([d for _, _, d in tiles])
    th0, dec0, _ = tiles[0]
    await write_wide(ax, R_HDR, TT.pack(TT.HDR_FIELDS, TT.hdr_vals(th0, dec0, 0)), HDR_WORDS)
    await write_wide(ax, R_RH, TT.pack(TD.REC_FIELDS, TD.rec_vals(th0)), RH_WORDS)
    await write_wide(ax, HR.R_IH, TT.pack(HR.IHDR_FIELDS, HR.ihdr_vals(th0)), HR.IH_WORDS)
    if len(tiles) == 1:                                              # lane 0, the header's columns: TILE_ENG is 0
        lanes, seq = [0], HR.tile_regs([0], spans)
    else:
        lanes, seq = HR.tile_row_regs([(th.MiColStart, th.MiColEnd) for th, _, _ in tiles], spans, te, tpe)
    for a, v in seq:
        await ax.write(a, v)
    for i, row in enumerate([] if rows is False else (M.default_rows(th0.base_q_idx) if rows is None else rows)):
        await write_wide(ax, R_DEF, row, 8)
        await ax.write(R_DEF_ADDR, i)
    if clocks: await HR.count_on(ax, clocks.resume())
    await ax.write(R_START, START_TILE)
    cocotb.log.info(f"{tag}: {len(tiles)} tiles started on lanes {lanes}, cols {[(th.MiColStart, th.MiColEnd) for th, _, _ in tiles]}, at {[f'0x{a:x}+{n}' for a, n in spans]}")
    reads = 0
    # TS_DONE_MAX: status reads, 128 clocks apart, after which a tile row stands still (the default is 2.6 s of the card's time at 100 MHz)
    done_max = int(os.environ.get("TS_DONE_MAX", "2000000"))
    while True:
        st = await ax.read(R_STATUS)
        reads += 1
        if reads % 4000 == 0:
            cocotb.log.info(f"{tag}: done poll read {reads}: status 0x{st:08x}")
        if (st & ST_TILE_DONE and not st & HR.ST_TILE_OWED) or st & ST_UNSUP:
            break
        assert reads < done_max, f"{tag}: no tile done after {reads} status reads (last 0x{st:08x}): lanes {lanes}"
        await ClockCycles(ax.clk, 128)
    if clocks: await HR.count_on(ax, clocks.pause())
    cocotb.log.info(f"{tag}: done poll finished after {reads} reads: status 0x{st:08x}")
    assert not (st & ST_UNSUP), f"{tag}: RTL flagged unsupported syntax"
    buf.give_back()
    if len(tiles) > 1:
        await ax.write(HR.R_TILE_ENG, 0)
    stats["tiles"] += len(tiles)
    stats["bytes"] += sum(len(d) for _, _, d in tiles)
    stats["max_tile"] = max([stats.get("max_tile", 0)] + [len(d) for _, _, d in tiles])
    return lanes


async def check_cdf_readback(ax, dec, tag, stats, rows=None):
    """DEF_ADDR bit 31: the working store's rows after the tile must be the model's adapted CDFs (counters too)."""
    want = M.rows_of(dec.cdf)
    if rows is None:
        rows = range(M.ROWS)
    bad = 0
    for i in rows:
        await ax.write(R_DEF_ADDR, i | (1 << 31))
        v = 0
        for k in range(8):
            v |= (await ax.read(R_DEF + 4 * k)) << (32 * k)
        if v != want[i]:
            bad += 1
            if bad <= 5:
                name = next(n for n in M.TABLES if M.MAP[n]["base"] <= i < M.MAP[n]["base"] + M.MAP[n]["rows"])
                cocotb.log.info(f"{tag}: CDF row {i} ({name}+{i - M.MAP[name]['base']}) RTL {v:062x} model {want[i]:062x}")
    assert bad == 0, f"{tag}: {bad} CDF rows differ after the tile"
    stats["rb_checks"] = stats.get("rb_checks", 0) + 1


def flush_job(dut, w):
    """The state of a decoder whose filter chain has done a picture of one band, luma w columns wide, of which nothing is flushed yet: what
    rtl/pic_flush.sv finds in its queue and rtl/dec_top.sv checks its answers against, by deposit. Nothing was filtered, so what the flush
    reads is not compared with what was written."""
    fl = dut.u_flush
    ring = int(dut.FRAME_URAM.value) != 0 and int(dut.FRAME_WIN2.value) != 0
    fl.fq_w.value = (int(fl.fq_r.value) + (-(-w // int(dut.FL_STRIP.value)) if ring else 1)) % 16
    for dec in decoders(dut):
        dec.flushed_cnt.value = 0; dec.fc_next.value = int(dec.n_rows.value); dec.rel_next.value = 1
        if ring:
            sl = dec.g_fb2_ring.u_fb2.u_slots
            sl.base.value = -(-w // 128); sl.freed.value = 0; dec.g_fb2_ring.tg_off.value = 1
