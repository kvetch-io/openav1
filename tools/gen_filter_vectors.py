#!/usr/bin/env python3
"""gen_filter_vectors.py <repository's tb/vectors or another dir>: write the inter frames for the unit tests of the deblocking edge
decision (lf_edge_inter/, tb/lf_edge_vec.py) and of the streaming CDEF stage (cdef_stream_inter/, tb/cdef_vec.py) (AV1-23).

Block sizes, transform sizes, skip flags, references, segments and pictures are those of our own streams in
streams/inter, decoded by the Python model. FRAMES says which. "coded": the filter parameters are the stream's own.
"drawn": they are drawn here from a fixed seed, because an encoder writes few of the values the decoder must take:
sharpness, reference, mode, segment and per-block deltas, eight CDEF strengths in one frame. Segment ids and per-block
deltas are drawn a 64x64 block, and one 8x8 block in ten gets drawn skip flags for CDEF. The expected results are
lf_model's and cdef_model's. For a drawn frame no other decoder has seen these parameters."""
import copy
import gzip
import pickle
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "tb"), str(ROOT / "tools")]
import cdef_model as cdm                                                 # noqa: E402
import cdef_vec as cdv                                                   # noqa: E402
import dec_host_tb as TH                                                 # noqa: E402
import lf_edge_vec as lev                                                # noqa: E402
import lf_model as lfm                                                   # noqa: E402
import xcheck_frame as xf                                                # noqa: E402
import xcheck_inter as xi                                                # noqa: E402

FRAMES = [  # suite, stream, coded frame, parameters, seed
    ("lf", "inter_walls_10bit", 4, "coded", 0), ("lf", "inter_walls_10bit", 5, "drawn", 1), ("lf", "inter_wedge_8bit", 8, "drawn", 2),
    ("lf", "inter_wedge_8bit", 2, "drawn", 3), ("lf", "seg_tall_8bit", 1, "drawn", 4), ("lf", "inter_obmc_8bit", 7, "drawn", 5),
    ("cdef", "inter_walls_10bit", 5, "coded", 0), ("cdef", "inter_walls_10bit", 4, "drawn", 1), ("cdef", "inter_obmc_8bit", 7, "drawn", 2),
    ("cdef", "seg_tall_8bit", 1, "drawn", 3), ("cdef", "te4_flat_8bit", 3, "coded", 0), ("cdef", "inter_10bit", 6, "drawn", 4)]


def delta(rng, p):
    """Mostly small, so that levels stay in range and the edges are filtered; now and then anything the field holds."""
    return rng.randint(-63, 63) if rng.random() < p else rng.randint(-8, 8)


def draw_lf(h, state, rng):
    h.loop_filter_level = [rng.randint(12, 50) for _ in range(4)]; h.loop_filter_sharpness = rng.randint(0, 7); h.loop_filter_delta_enabled = 1
    h.loop_filter_ref_deltas = [delta(rng, 0.2) for _ in range(8)]; h.loop_filter_mode_deltas = [delta(rng, 0.2) for _ in range(2)]
    h.delta_lf_present = 1; h.delta_lf_multi = rng.randint(0, 1); h.segmentation_enabled = 1
    en = [list(e) for e in h.FeatureEnabled]; dat = [list(e) for e in h.FeatureData]
    for s in range(8):
        for f in range(1, 5):                                            # the four deblocking features
            en[s][f] = int(rng.random() < 0.4); dat[s][f] = delta(rng, 0.2) if en[s][f] else 0
    h.FeatureEnabled, h.FeatureData = en, dat
    sb = {}                                                              # a segment and a set of deltas a 64x64 block
    for r in range(h.MiRows):
        for c in range(h.MiCols):
            k = (r >> 4, c >> 4)
            if k not in sb:
                sb[k] = (rng.randint(0, 7), [delta(rng, 0.2) for _ in range(4)])
            state.SegmentIds[r][c], state.DeltaLFs[r][c] = sb[k]


def draw_cdef(h, state, rng):
    h.cdef_y_strengths = [rng.randint(0, 63) for _ in range(8)]; h.cdef_y_strengths[rng.randint(0, 7)] = 0
    h.cdef_uv_strengths = [rng.randint(0, 63) for _ in range(8)]; h.cdef_damping = rng.randint(3, 6)
    state.cdef_idx = {k: v if v < 0 else (n + n // 8) % 8 for n, (k, v) in enumerate(sorted(state.cdef_idx.items()))}
    for r in range(0, h.MiRows, 2):                                      # 8x8 blocks of four 4x4 blocks with one or none that is not skipped
        for c in range(0, h.MiCols, 2):
            if rng.random() < 0.1:
                k = rng.randint(0, 4)
                for n, (y, x) in enumerate(((r, c), (r + 1, c), (r, c + 1), (r + 1, c + 1))):
                    if y < h.MiRows and x < h.MiCols:
                        state.Skips[y][x] = int(n != k)


def main(out):
    want = {}
    for n, (suite, stream, k, how, seed) in enumerate(FRAMES):
        want.setdefault(stream, []).append((n, suite, k, how, seed))
    real = TH.model_filters; seen = []
    for stream, jobs in want.items():
        count = [0]

        def filters(hdr, decs, planes, stream=stream, jobs=jobs, count=count):
            k = count[0]; count[0] += 1
            for n, suite, frame, how, seed in jobs:
                if frame != k:
                    continue
                h = copy.copy(hdr); state = xf.FrameState(h); rng = random.Random(seed); tag = f"{stream} frame {k}, {how} parameters"
                for d in decs:
                    state.add(d)
                if suite == "lf":
                    if how == "drawn":
                        draw_lf(h, state, rng)
                    v = lev.vectors(h, state, decs[0], tag); f = Path(out) / "lf_edge_inter" / f"lfvec_inter_{n:02d}.pkl.gz"
                    assert v and v["inter_positions"], f"{tag}: nothing to test"
                else:
                    dbl = copy.deepcopy(planes); lfm.LoopFilter(h, state, dbl).apply()       # the picture CDEF gets in the stream
                    if how == "drawn":
                        draw_cdef(h, state, rng)
                    v = cdv.pack(h, state, dbl, cdm.Cdef(h, state, dbl).apply(), tag); f = Path(out) / "cdef_stream_inter" / f"cdefvec_inter_{n:02d}.pkl.gz"
                f.parent.mkdir(parents=True, exist_ok=True)
                with open(f, "wb") as fh, gzip.GzipFile("", "wb", 9, fh, 0) as gz:               # no name, no time: the same bytes every run
                    pickle.dump(v, gz, protocol=4)
                seen.append(n); print(f.name, tag, flush=True)
            return real(hdr, decs, planes)
        TH.model_filters = filters
        last = max(j[2] for j in jobs)
        for _ in xi.pictures(ROOT / "streams/inter" / f"{stream}.ivf"):
            if count[0] > last:
                break
    assert sorted(seen) == list(range(len(FRAMES))), "a frame of FRAMES was not reached"


if __name__ == "__main__":
    main(sys.argv[1])
