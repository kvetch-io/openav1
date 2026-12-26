#!/usr/bin/env python3
"""gen_lr_tall.py <w> <h> <seed> <out.ivf>: a tall 8-bit intra frame with loop restoration in units of 64 pixels, whole
64x64 blocks without coefficients, one tile. The parser then runs far ahead of the restoration filter (BUG-76).

tb/vectors/lr64x1088.ivf (suite dec_host_lr_rows) is `tools/gen_lr_tall.py 64 1088 5 tb/vectors/lr64x1088.ivf`."""
import sys
import gen_stream as g

base = g.make_pick


def make_pick(rng, holder):
    p = base(rng, holder)
    return lambda cdf, n, name: 0 if name == "partition" else 1 if name in ("all_zero", "skip") else p(cdf, n, name)


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    g.make_pick = make_pick
    w, h, seed = map(int, sys.argv[1:4])
    data, info = g.generate(seed, dict(w=w, h=h, bd=8, fmt="420", force=dict(
        sb128=0, tile_cols_log2=0, tile_rows_log2=0, lr_unit_shift=0, lr_uv_shift=0, FrameRestorationType=[3, 3, 3],
        segmentation_enabled=0, delta_q_present=0, delta_lf_present=0, loop_filter_level=[20, 20, 20, 20])))
    with open(sys.argv[4], "wb") as f:
        f.write(data)
    print(sys.argv[4], len(data), "bytes")
