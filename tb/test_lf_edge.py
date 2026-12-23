"""The deblocking edge decision (rtl/lf_edge.sv, combinational) against lf_model on whole frames: for every plane,
pass and 4x4 position the module gets the frame header, the mode info of the position and of its neighbour across the
edge and the two transform sizes, as the streaming stage will supply them: the neighbour first by itself, for the
{size class, level} the module makes of it (ent), then the position with that beside it. The {size class, level} of the
edge must equal what lf_model would call the sample filter with (or level 0 where the model does not filter); limit,
blimit and thresh are functions of the level (7.14.4), formed in lf_stream and tested there.
Env: TS_SEEDS / TS_W / TS_H / TS_FMT (generated intra frames), TS_IVF (frame 0 of real streams), TS_LF_VEC=<dir>
(frames dumped by a decoder test bench run with TS_LF_VEC_OUT=<dir>: inter frames; see tb/lf_edge_vec.py)."""
import copy
import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.triggers import Timer

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import lf_model as lfm                  # noqa: E402
import recon_model as rm                # noqa: E402
import test_tile_syntax as TT           # noqa: E402
import xcheck_frame as xf               # noqa: E402

import lf_edge_vec as lv                # noqa: E402


async def run_vectors(dut, v, stats):
    tag = v["tag"]
    dut.hdr.value = v["hdr"]; dut.lh.value = v["lh"]
    for (plane, pss, row, col, cur, prv, cur_tx, prv_tx, exp) in v["vec"]:
        dut.plane.value = plane; dut.pss.value = pss; dut.row.value = row; dut.col.value = col
        dut.cur.value = prv; dut.cur_tx.value = prv_tx
        await Timer(1, "ns")
        dut.prv.value = int(dut.ent.value); dut.cur.value = cur; dut.cur_tx.value = cur_tx
        await Timer(1, "ns")
        got = int(dut.par.value)
        if exp is None:
            assert (got & 63) == 0, f"{tag} plane {plane} pass {pss} ({row}, {col}): level {got & 63}, the model does not filter"
            stats["off"] += 1
        else:
            fs, limit, blimit, thresh = exp
            lvl = (blimit - limit) // 2 - 2                   # blimit = 2 (lvl + 2) + limit
            assert thresh == lvl >> 4
            assert (4 << (got >> 6), got & 63) == (fs, lvl), (f"{tag} plane {plane} pass {pss} ({row}, {col}): size {4 << (got >> 6)} level {got & 63}, "
                                                              f"model size {fs} level {lvl}")
            stats["on"] += 1
            stats[f"size{fs}"] = stats.get(f"size{fs}", 0) + 1
    stats["frames"] += 1
    stats["inter_positions"] += v["inter_positions"]; stats["positions"] += v["positions"]


def fuzz_params(hdr, rng):
    """The same frame under other deblocking parameters: a generated frame draws one set, so seven seeds held no
    sharpness of 4 and no segment whose level crosses 32, where the deltas' shift changes (docs/mutation-survey.md)."""
    h = copy.copy(hdr)
    h.loop_filter_level = [rng.choice([0, rng.randint(1, 63), rng.randint(24, 40)]) for _ in range(4)]
    if not (h.loop_filter_level[0] or h.loop_filter_level[1]): h.loop_filter_level[0] = rng.randint(1, 63)
    h.loop_filter_sharpness = rng.randint(0, 7)
    h.loop_filter_delta_enabled = rng.choice([0, 1, 1])
    h.loop_filter_ref_deltas = [rng.randint(-63, 63) if rng.random() < 0.3 else rng.randint(-12, 12) for _ in range(8)]
    h.loop_filter_mode_deltas = [rng.randint(-12, 12) for _ in range(2)]
    h.segmentation_enabled = 1
    en = [list(e) for e in hdr.FeatureEnabled]; dat = [list(e) for e in hdr.FeatureData]
    for s in range(8):
        for f in range(1, 5):
            en[s][f] = int(rng.random() < 0.6); dat[s][f] = rng.randint(-40, 40) if en[s][f] else 0
    h.FeatureEnabled, h.FeatureData = en, dat
    return h


async def one_frame(dut, tiles, tag, stats, fuzz=0):
    frame = {}; decs = []
    for th, data in tiles:
        dec = rm.FrameRecon(th, data, frame); dec.decode_tile(); decs.append(dec)
    hdr = tiles[0][0]
    state = xf.FrameState(hdr)
    for _d in decs:
        state.add(_d)
    v = lv.vectors(hdr, state, decs[0], tag)
    if v is None:
        stats["skipped"] += 1
        return
    await run_vectors(dut, v, stats)
    rng = random.Random(tag)
    for k in range(fuzz):
        h = fuzz_params(hdr, rng)
        v = lv.vectors(h, state, decs[0], f"{tag} params {k} (levels {h.loop_filter_level} sharpness {h.loop_filter_sharpness})")
        v["vec"] = rng.sample(v["vec"], min(1000, len(v["vec"])))
        await run_vectors(dut, v, stats)
        stats["param_sets"] += 1


@cocotb.test()
async def lf_edge_vs_model(dut):
    seeds = [int(x) for x in os.environ.get("TS_SEEDS", "2,3,7,20").split(",") if x]
    W = int(os.environ.get("TS_W", "128")); H = int(os.environ.get("TS_H", "96"))
    stats = dict(frames=0, on=0, off=0, skipped=0, inter_positions=0, positions=0, param_sets=0)
    ivfs = [p for p in os.environ.get("TS_IVF", "").split(",") if p]
    vdir = os.environ.get("TS_LF_VEC", "")
    if vdir:                                                 # frames dumped by a decoder test bench (lf_edge_vec.dump)
        import pickle
        import gzip
        files = sorted(list(Path(vdir).glob("lfvec_*.pkl")) + list(Path(vdir).glob("lfvec_*.pkl.gz")))
        assert files, f"no vector files in {vdir}"
        for f in files:
            with (gzip.open(f, "rb") if f.suffix == ".gz" else open(f, "rb")) as fh:
                await run_vectors(dut, pickle.load(fh), stats)
        assert stats["inter_positions"] > 0, f"the dumped frames have no inter position: {stats}"
    elif ivfs:
        import obu_parser as op
        for path in ivfs:
            d = op.parse_file(path)                          # .ivf, or Argon's .obu
            await one_frame(dut, [d.tiles[i] for i in d.frames[0]], f"{Path(path).name} frame 0", stats)
    else:
        for seed in seeds:
            fmt = os.environ.get("TS_FMT") or random.Random(seed * 7).choice(["420", "444", "mono", "422"])
            try:
                d, args = TT.gen(seed, W, H, fmt)
            except Exception:
                stats["skipped"] += 1
                continue
            await one_frame(dut, d.tiles, f"seed {seed} {fmt} bd{args['bd']} {W}x{H}", stats, fuzz=int(os.environ.get("LFE_PARAMS", "16")))
    assert stats["frames"] > 0 and stats["on"] > 1000 and stats["off"] > 1000, stats
    dut._log.info(f"OK: {stats}")
