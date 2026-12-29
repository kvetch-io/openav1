"""dec_top with whole tile rows on its lanes (TE engines, TPE tile columns each: rtl/tile_engines.sv, docs/eight-columns.md
section 13, K60-179), against the model, once for every way the host could hand out the columns.

The model decodes a frame once; the RTL then decodes it once per pairing, each time compared with the same picture, and
each lane's working CDFs with that tile's. A pairing is written as the columns of each engine: "0+3/1+2" is columns 0
and 3 on engine 0. The tile rows of a frame take the pairings in turn, so one follows another without a reset; every
pairing leads once. Runs with TPE = 1 too (one column an engine), to compare the clocks of two RTL versions.

Env: TS_IVF=<stream>[,...] and / or TS_SEEDS (+ TS_W, TS_H, TS_FMT, TS_BD, TS_SCREEN, TS_FORCE: generated one-frame
streams, tb/test_tile_syntax.py gen; tile_cols_log2=2 in TS_FORCE for four columns), TS_FRAMES (decoded-frame indices; the
model alone decodes the frames before), TS_STAGE (recon | lr), TS_PAIRS (all, or the pairings by name, "0+3/1+2,0+1/2+3"),
TS_FEED_GAP=N,M (no byte on a lane for M clocks after every N), TS_ROWSTEP=N (compare every Nth line only, for 2160p frames), TS_NEED=<name>:<n>[,...]: the run fails unless the
frames it ran held that much (tb/features.py).
"""
import itertools
import os
from pathlib import Path

import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, First, ReadOnly, RisingEdge, Timer
from cocotb.utils import get_sim_time

import features
import test_dec_top as TD
import test_dec_inter as DI
import test_tile_syntax as TT
import seq_model as sm
import superres_model as srm
import cdf_map as M
import obu_parser as op
from axi_mem import AxiMem

TE = int(os.environ.get("TE", "1"))
TPE = int(os.environ.get("TPE", "1"))
NL = TE * TPE
ROWSTEP = int(os.environ.get("TS_ROWSTEP", "1"))


async def err_up(err):
    """Until any bit of dec_top's err is up."""
    while not int(err.value):
        await err.value_change


def pairings(n):
    """Every way to put n columns on TE engines, at most TPE each: a tuple of each engine's columns, ascending."""
    out = []
    for where in itertools.product(range(TE), repeat=n):
        eng = tuple(tuple(c for c in range(n) if where[c] == e) for e in range(TE))
        if all(len(x) <= TPE for x in eng):
            out.append(eng)
    return out


def name_of(pairing):
    return "/".join("+".join(map(str, e)) or "-" for e in pairing)


async def run_tile_row(dut, tiles, pairing, tag, stats, rows, need, name):
    """One tile row: tiles = [(header, dec, data)] from left to right, pairing[e] = the columns of engine e."""
    th0, dec0, _ = tiles[0]
    dut.hdr.value = TT.pack(TT.HDR_FIELDS, TT.hdr_vals(th0, dec0, 0))
    dut.rh.value = TT.pack(TD.REC_FIELDS, TD.rec_vals(th0))
    lane_of = {c: TPE * e + t for e, cols in enumerate(pairing) for t, c in enumerate(cols)}
    miw = len(dut.col_start) // NL
    lw = max(1, (NL - 1).bit_length())
    cs = ce = order = mask = 0
    lanes = [b""] * NL
    left = [lane_of[c] for c in range(len(tiles))] + [x for x in range(NL) if x not in lane_of.values()]
    for p, l in enumerate(left):
        order |= l << (lw * p)
    for c, (th, _, data) in enumerate(tiles):
        l = lane_of[c]
        mask |= 1 << l
        cs |= th.MiColStart << (miw * l)
        ce |= th.MiColEnd << (miw * l)
        lanes[l] = data
    dut.eng_mask.value, dut.col_start.value, dut.col_end.value = mask, cs, ce
    if hasattr(dut, "lane_order"):
        dut.lane_order.value = order
    await TD.drive_rows(dut, rows)
    dut.tile_start.value = 1
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    dut.tile_start.value = 0
    TD.start_feed(dut, TT.feed_lanes(dut, lanes))
    t0 = get_sim_time("ns")
    limit = int(os.environ.get("TS_ROW_LIMIT", "4000000"))
    await First(RisingEdge(dut.tile_done), cocotb.start_soon(err_up(dut.err)), Timer(limit * 10, "ns"))
    cycles = round((get_sim_time("ns") - t0) / 10)
    await ReadOnly()
    assert not int(dut.err.value), f"{tag}: err 0x{int(dut.err.value):x}: RTL flagged an unsupported feature after {cycles} clocks"
    if not int(dut.tile_done.value):
        t = dut.u_ts
        state = " ".join(f"{n}={getattr(t, n).value}" for n in ("cur", "pos", "row_valid", "cur_row", "h_valid", "done_lvl", "exhausted", "e_busy", "rc_busy", "new_row", "new_col") if hasattr(t, n))
        raise AssertionError(f"{tag}: {name_of(pairing)}: no tile_done after {cycles} clocks; {state} (te_trace.txt has the arbiter's steps)")
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    # each lane's working CDFs are its tile's
    for c, (_, dec, _) in enumerate(tiles):
        if not hasattr(dec, "want_cdf"):
            dec.want_cdf = M.rows_of(dec.cdf)
        dut.rb_sel.value = lane_of[c]
        bad = [i for i, v in enumerate(await TT.read_rows(dut)) if v != dec.want_cdf[i]]
        assert not bad, f"{tag}: column {c} on lane {lane_of[c]}: {len(bad)} CDF rows are not the tile's, first {bad[:8]}"
        stats["cdfs"] += 1
    ho = {k: int(getattr(dut.u_ts, k).value) for k in ("ho_n", "ho_wait", "ho_max", "ho_ready", "ho_ready_max")} if hasattr(dut.u_ts, "ho_n") else {}
    dut._log.info(f"{tag}: {name_of(pairing)}: {cycles} clocks" + (f"; hand-offs {ho['ho_n']}, waited {ho['ho_wait']} (longest {ho['ho_max']}), with the next lane ready "
                  f"{ho['ho_ready']} (longest {ho['ho_ready_max']})" if ho else ""))
    stats["cycles"] += cycles
    stats["tiles"] += len(tiles)
    for k, v in ho.items():
        stats[k] = max(stats.get(k, 0), v) if k.endswith("max") else stats.get(k, 0) + v
    pal = [any(b["pal"] != (0, 0) for b in dec.blocks) for _, dec, _ in tiles]
    n = sum(1 for e in pairing if len(e) == 2 and pal[e[0]] and pal[e[1]])
    stats["palpairs"] += n
    need.note(name, "palpairs", n)
    return cycles


async def same_picture(dut, hdr, planes):
    """The host port's picture against the model's, four samples a read (test_dec_top.compare_frame explains a mismatch)."""
    for plane in range(hdr.NumPlanes):
        sx, sy = (hdr.subsampling_x, hdr.subsampling_y) if plane else (0, 0)
        W, H = ((hdr.UpscaledWidth + sx) >> sx, (hdr.FrameHeight + sy) >> sy) if TD.STAGE == "lr" else ((hdr.MiCols * 4) >> sx, (hdr.MiRows * 4) >> sy)
        dut.h_plane.value = plane
        for y in range(0, H, ROWSTEP):
            dut.h_y.value = y
            for x in range(0, W, 4):
                dut.h_x.value = x
                await RisingEdge(dut.clk)
                await RisingEdge(dut.clk)
                await ReadOnly()
                g = int(dut.h_rdata4.value)
                await Timer(1, "ns")
                if any((g >> (PW * i)) & PMASK != planes[plane][y][x + i] for i in range(min(4, W - x))):
                    return False
    return True


def sources():
    for path in [p for p in os.environ.get("TS_IVF", "").split(",") if p]:
        d = op.Decoder()
        raw = Path(path).read_bytes()
        d.feed_annexb(raw) if path.endswith(".obu") else d.feed_ivf(raw)
        yield Path(path).name, d
    for seed in [int(x) for x in os.environ.get("TS_SEEDS", "").split(",") if x]:
        d, args = TT.gen(seed, int(os.environ.get("TS_W", "256")), int(os.environ.get("TS_H", "192")), os.environ.get("TS_FMT", "420"))
        yield f"seed {seed} bd{args['bd']} sb{128 if args['sb128'] else 64}", d


async def start(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("in_valid", "in_eos", "in_data", "def_we", "def_grp", "rb_grp", "rb_en", "rb_addr", "rb_sel", "tile_start", "hdr", "ihdr", "rh", "lh", "ch", "eng_mask", "col_start", "col_end", "lane_order",
              "frame_start", "n_tile_cols", "h_buf", "fl_re", "h_plane", "h_x", "h_y", "mf_we", "sp_we", "flush_done", "ld_start",
              "ref_slot", "ref_planes", "ref_dims", "ref_scales", "ref_fmt16", "ref_pk10", "cur_pk10"):
        if hasattr(dut, s):
            getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk)


@cocotb.test(skip=bool(os.environ.get("TS_LIMIT_ONLY")))
async def rows_on_lanes(dut):
    assert len(dut.eng_mask) == NL, f"the build has {len(dut.eng_mask)} lanes, TE x TPE says {NL}"
    mem = AxiMem(dut, dut.clk, seed=1, stall=float(os.environ.get("TS_AXI_STALL", "0.2")))
    await start(dut)
    cocotb.start_soon(mem.run_read())
    cocotb.start_soon(mem.reader("m_rf_axi_").run_read())
    stats = dict(frames=0, pictures=0, pixels=0, tiles=0, cycles=0, cdfs=0, row_step=ROWSTEP, palpairs=0, lrunits=0, inter=0, inter_frames=0, ref_loads=0, stage=TD.STAGE)
    need = features.Need(TD.STAGE)
    per = {}                                                 # pairing -> [tile rows, clocks]
    want = os.environ.get("TS_PAIRS", "all")
    sel = {int(x) for x in os.environ.get("TS_FRAMES", "").split(",") if x}
    for name, d in sources():
        seq = sm.SequenceState()
        store, loaded = {}, {}
        hdr_iter = iter(d.frame_headers)
        for fi, tile_idx in enumerate(d.frames):
            if sel and fi > max(sel):
                break
            for ph in hdr_iter:
                if not ph.show_existing_frame:
                    break
                seq.show_existing(ph)
                if ph.frame_type == 0 and ph.frame_to_show_map_idx in store:
                    for i in range(8):
                        store[i] = store[ph.frame_to_show_map_idx]
            ctx = seq.start_frame(ph)
            th0 = d.tiles[tile_idx[0]][0]
            tag = f"{name} frame {fi}"
            frame = {"refs": store}
            trows, decs, summaries, events, blocks = {}, [], [], [], []
            for k, ti in enumerate(tile_idx):
                th, data = d.tiles[ti]
                dec = TD.RecFrame(th, data, frame, ctx=ctx)
                dec.decode_tile()
                decs.append(dec)
                summaries.append(sm.TileSummary(dec, keep_cdf=(k == ph.context_update_tile_id)))
                events += dec.pred_events + dec.recon_events
                blocks += dec.blocks
                trows.setdefault(th.MiRowStart, []).append((th, dec, data))
            trows = [sorted(v, key=lambda t: t[0].MiColStart) for _, v in sorted(trows.items())]
            ncol = len(trows[0])
            if sel and fi not in sel:
                planes_cmp = srm.upscale(th0, frame["planes"]) if ph.use_superres else frame["planes"]
            else:
                assert ncol <= NL, f"{tag}: {ncol} tile columns, {NL} lanes"
                dut.ihdr.value = TT.pack(TT.IHDR_FIELDS, TT.ihdr_vals(th0))
                await TT.load_frame_state(dut, ph, ctx)
                if not ph.FrameIsIntra:
                    DI.load_refs(dut, mem, loaded, store, ph, th0, tag, stats)
                rows = M.rows_of(ctx.cdfs) if ctx.cdfs is not None else M.default_rows(th0.base_q_idx)
                ways = pairings(ncol)
                if want != "all":
                    ways = [w for w in ways if name_of(w) in want.split(",")]
                    assert ways, f"{tag}: none of TS_PAIRS={want} is a pairing of {ncol} columns"
                planes_cmp = None
                for w in range(len(ways)):
                    await TD.pipe_start(dut, th0, ncol)
                    clocks = 0
                    for r, tiles in enumerate(trows):
                        way = ways[(w + r) % len(ways)]
                        c = await run_tile_row(dut, tiles, way, f"{tag} row {r}", stats, rows, need, name)
                        p = per.setdefault(name_of(way), [0, 0]); p[0] += 1; p[1] += c
                        clocks += c
                    if planes_cmp is None:
                        planes_cmp, buf = await TD.finish_frame(dut, th0, decs, frame["planes"], tag, stats)
                    else:
                        await TD.pipe_wait(dut, th0, tag, stats)
                    dut.h_buf.value = buf
                    if not await same_picture(dut, th0, planes_cmp):
                        await TD.compare_frame(dut, th0, planes_cmp, f"{tag} pairing {name_of(ways[w])} first", stats, events, blocks)
                        raise AssertionError(f"{tag} pairing {name_of(ways[w])}: the picture differs, and does not when read again")
                    stats["pictures"] += 1
                    dut._log.info(f"{tag}: identical with {name_of(ways[w])} first ({ncol} columns, {len(trows)} tile rows, {clocks} clocks)")
                stats["frames"] += 1
                stats["inter"] += sum(1 for b in blocks if b.get("inter"))
                need.add(name, th0, decs)
                stats["lrunits"] += sum(1 for dec in decs for t in dec.LrType.values() if t)
            seq.end_frame(ph, summaries, frame_cdfs=ctx.cdfs)
            ref = DI.ref_planes_of(th0, planes_cmp) if not (sel and fi not in sel) else planes_cmp
            for i in range(8):
                if (ph.refresh_frame_flags >> i) & 1:
                    store[i] = dict(planes=ref, upscaled_width=ph.UpscaledWidth, frame_height=ph.FrameHeight, hdr=th0, gen=fi)
    assert not mem.errors, f"AXI errors: {mem.errors[:4]}"
    for n, (k, c) in sorted(per.items()):
        dut._log.info(f"pairing {n}: {k} tile rows, {c} clocks")
    need.close(dut._log.info)
    assert stats["pictures"], "no picture was compared"
    dut._log.info(f"OK: {stats}")


@cocotb.test(skip=not os.environ.get("TS_LIMIT_ONLY"))
async def columns_limit(dut):
    """TS_LIMIT_ONLY=1, a window build (FRAME_WIN > 0): as many tile columns as lanes are taken, one more is refused,
    and so are columns that do not start together (superblocks would reach the filter chain out of raster order: K60-266)."""
    await start(dut)
    d, _ = TT.gen(3, 256, 64, "420")
    th = d.tiles[0][0]
    for n, started, refused in ((NL, NL, 0), (NL + 1, NL, 1), (TE, TE, 0), (NL, 1, 1)):
        dut.rst.value = 1
        await ClockCycles(dut.clk, 3)
        dut.rst.value = 0
        await TD.pipe_start(dut, th, n)
        dut.hdr.value = TT.pack(TT.HDR_FIELDS, dict(TT.hdr_vals(th), sb128=0))
        dut.eng_mask.value = (1 << started) - 1
        miw, lw = len(dut.col_start) // NL, max(1, (NL - 1).bit_length())
        dut.col_start.value = sum((16 * l) << (miw * l) for l in range(NL)); dut.col_end.value = sum((16 * l + 16) << (miw * l) for l in range(NL))
        if hasattr(dut, "lane_order"):
            dut.lane_order.value = sum(l << (lw * l) for l in range(NL))
        await ClockCycles(dut.clk, 4)
        dut.tile_start.value = 1
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
        dut.tile_start.value = 0
        await ClockCycles(dut.clk, 200)
        assert bool(int(dut.err.value)) == refused, f"{started} of {n} tile columns started, {NL} lanes: err = {dut.err.value}"
        dut._log.info(f"{started} of {n} tile columns started, {NL} lanes: unsupported {refused}")
    dut._log.info(f"OK: {dict(lanes=NL)}")
