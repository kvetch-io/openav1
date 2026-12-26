#!/usr/bin/env python3
"""stream_features.py <stream> [<replacement>] [--all] [--jobs N] [--pool <stream>...]: what a stream exercises, counted from the stream itself by the
syntax model (tb/tile_model.py), not from the encoder's options (AV1-23).

With two streams: both columns, and a mark on every row where the second has less: GONE for a count that fell to nothing
or a value of the first one's set that the second never has, LESS for a smaller count. --pool names, on a marked row, the
stream among others that has the most of it, "enough" when that is at least what the first stream has. Rows equal in both
are left out unless --all. Exit 1 when a row is marked, so a replacement that covers less is noticed before it goes in. Counts are of coded frames, blocks or transform blocks; a set
lists the values seen (filter levels, dampings, ...). The names are the specification's.
A count says that a tool is used, not that a fault in it would be seen: that takes a deliberate fault."""
import argparse
import collections
import multiprocessing
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent)); sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tb"))
import mask_census as mc                                                 # noqa: E402
import obu_parser as op                                                  # noqa: E402
import tile_model as tm                                                  # noqa: E402

T = tm.T
FT = ("key", "inter", "intra-only", "switch")
LR = ("none", "Wiener", "self-guided", "switchable")
UNIT = {tm.RESTORE_NONE: "none", tm.RESTORE_WIENER: "Wiener", tm.RESTORE_SGRPROJ: "self-guided"}
MODES = ("DC", "V", "H", "D45", "D135", "D113", "D157", "D203", "D67", "SMOOTH", "SMOOTH_V", "SMOOTH_H", "PAETH", "CFL")


class Census(tm.TileDecoder):
    """The tile decoder with a count of transform blocks that have coefficients (their dequantised values are not needed)."""
    def reconstruct_dequant(self, plane, x, y, txSz, eob):
        self.tx = getattr(self, "tx", collections.Counter())
        self.tx[("Y" if plane == 0 else "UV", f"{T.Tx_Width[txSz]}x{T.Tx_Height[txSz]}", "WHT" if self.Lossless else self.PlaneTxType)] += 1
        return []


def features(path):
    """({row: count}, {row: set of values}) of a stream."""
    n = collections.Counter(); s = collections.defaultdict(set)
    d = op.parse_file(path)
    n["frames shown again (show_existing_frame)"] = sum(1 for h in d.frame_headers if h.show_existing_frame)
    for _, h, decs in mc.frames_of(path, Census):
        n["frames"] += 1; n[f"frames: {FT[h.frame_type]}"] += 1; n["frames hidden"] += not h.show_frame
        s["picture size"].add(f"{h.UpscaledWidth}x{h.FrameHeight}"); s["bit depth"].add(h.BitDepth); s["layout"].add(h.layout)
        s["superblock"].add(128 if h.use_128x128_superblock else 64); s["tile columns x rows"].add(f"{h.TileCols}x{h.TileRows}")
        s["context tile"].add(h.context_update_tile_id); s["interpolation filter (4: by block)"].add(getattr(h, "interpolation_filter", "-") if not h.FrameIsIntra else "-")
        s["tx mode"].add(h.TxMode)
        for name, v in (("super-resolution", h.use_superres), ("error resilient", h.error_resilient_mode), ("CDF update off", h.disable_cdf_update),
                        ("frame-end CDF update off", h.disable_frame_end_update_cdf), ("reduced_tx_set", h.reduced_tx_set), ("quantiser matrices", h.using_qmatrix),
                        ("delta q", h.delta_q_present), ("delta lf", h.delta_lf_present), ("delta lf multi", h.delta_lf_present and h.delta_lf_multi), ("lossless", h.CodedLossless),
                        ("screen content tools", h.allow_screen_content_tools), ("segmentation", h.segmentation_enabled), ("segmentation map update", h.segmentation_enabled and h.segmentation_update_map),
                        ("segmentation temporal update", h.segmentation_enabled and h.segmentation_temporal_update), ("motion field", getattr(h, "use_ref_frame_mvs", 0)),
                        ("compound allowed", h.reference_select), ("skip mode", h.skip_mode_present), ("warp allowed", h.allow_warped_motion),
                        ("high-precision vectors", getattr(h, "allow_high_precision_mv", 0)), ("integer vectors", getattr(h, "force_integer_mv", 0) and not h.FrameIsIntra),
                        ("no primary reference", h.primary_ref_frame == 7), ("global motion", any(getattr(h, "GmType", [0])[1:]))):
            n[f"frames: {name}"] += bool(v)
        lv = h.loop_filter_level; on = bool(lv[0] or lv[1])
        for name, v in (("Y vertical", lv[0]), ("Y horizontal", lv[1]), ("U", on and lv[2]), ("V", on and lv[3])):
            n[f"deblocking frames, {name}"] += bool(v)
            if v:
                s[f"deblocking levels, {name}"].add(v)
        if on:
            s["deblocking sharpness"].add(h.loop_filter_sharpness)
            if h.loop_filter_delta_enabled:
                s["deblocking reference deltas"].add(tuple(h.loop_filter_ref_deltas)); s["deblocking mode deltas"].add(tuple(h.loop_filter_mode_deltas))
        if h.enable_cdef and not h.CodedLossless and not h.allow_intrabc:
            k = 1 << h.cdef_bits; ys, uv = h.cdef_y_strengths[:k], h.cdef_uv_strengths[:k]; y = any(ys); c = any(uv)
            n["CDEF frames, Y"] += y; n["CDEF frames, UV"] += c
            if y or c:
                s["CDEF damping"].add(h.cdef_damping); s["CDEF strengths a frame"].add(k); s["CDEF Y strengths"].update(v for v in ys if v); s["CDEF UV strengths"].update(v for v in uv if v)
                for dec in decs:
                    for (r, col), v in dec.cdef_idx.items():
                        if not (r & 15 or col & 15) and r < h.MiRows and col < h.MiCols:
                            n["CDEF 64x64 units skipped" if v == -1 else "CDEF 64x64 units filtered"] += 1
        for p, name in enumerate("YUV"):
            n[f"restoration frames, {name}: {LR[h.FrameRestorationType[p]]}"] += h.FrameRestorationType[p] != 0
        for q, a in zip(h.FeatureEnabled, range(8)):
            if h.segmentation_enabled:
                s["segmentation features"].update(i for i, e in enumerate(q) if e)
        for dec in decs:
            for (p, _, _), t in dec.LrType.items():
                n[f"restoration units, {'YUV'[p]}: {UNIT.get(t, t)}"] += 1
            for (pl, size, ty), k in getattr(dec, "tx", {}).items():
                n[f"transform {pl} {size}"] += k; n[f"transform type {ty}"] += k
            for b in dec.blocks:
                block(n, s, b)
    return n, s


def block(n, s, b):
    n["blocks"] += 1; n["blocks skipped"] += bool(b["skip"])
    w, h = 4 * T.Num_4x4_Blocks_Wide[b["size"]], 4 * T.Num_4x4_Blocks_High[b["size"]]
    n[f"block size {w}x{h}"] += 1; s["segments used"].add(b["seg"])
    if b["intrabc"]:
        n["blocks: intra block copy"] += 1; return
    if not b["inter"]:
        n["blocks: intra"] += 1; n[f"intra Y {MODES[b['ymode']]}"] += 1; n["intra: angle delta"] += bool(b["angle"][0])
        n["intra: filter intra"] += bool(b["fi"]); n["intra: palette Y"] += bool(b["pal"][0]); n["intra: palette UV"] += bool(b["pal"][1])
        if b["uvmode"] is not None and 0 <= b["uvmode"] < len(MODES):
            n[f"intra UV {MODES[b['uvmode']]}"] += 1
        return
    n["blocks: inter"] += 1; n[f"inter: reference {b['ref'][0]} first"] += 1
    if b["ref"][1] > 0:
        n["inter: compound"] += 1; n[f"inter: compound with {b['ref'][1]}"] += 1
        n[f"compound type {b['compound_type']}"] += 1
    for k in tm.mask_kinds(b):
        n[f"inter: {k}"] += 1
    n["inter: local warp"] += b["ls"] is not None; n["inter: skip mode"] += bool(b["skip_mode"])
    s["block filters (Y, X)"].add(tuple(b["interp"]))
    n["inter: fractional vector"] += any(v & 7 for m in b["mvs"] for v in m)


def show(v):
    return ("{" + " ".join(str(x).replace(" ", "") for x in sorted(v, key=lambda x: (str(type(x)), x))) + "}") if isinstance(v, set) else str(v)


def compare(names, col, others, everything=False):
    """Print the rows of one or two streams; the number of marked ones."""
    marked = 0
    print(" | ".join(["row"] + names))
    for part in (1, 0):
        for k in dict.fromkeys(k for c in col for k in c[part]):
            v = [c[part].get(k, set() if part else 0) for c in col]; note = ""
            if len(v) == 2:
                gap = v[0] - v[1] if part else max(0, v[0] - v[1])
                if gap:
                    marked += 1; note = "   GONE" if part or not v[1] else "   LESS"
                    if others:
                        name, best = max(((o, len(gap & c[1].get(k, set())) if part else c[0].get(k, 0)) for o, c in others), key=lambda x: x[1])
                        note += f"; {name}: " + (f"{best} of {len(gap)} values" if part else f"{best}") + (", enough" if best >= (len(gap) if part else v[0]) else "") if best else "; nowhere in the pool"
            if everything or note or (len(v) == 1 and v[0]) or (len(v) == 2 and v[0] != v[1]):
                print(" | ".join([k] + [show(x) for x in v]) + note)
    return marked


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("stream", nargs="+", help="one stream, or the old one and its replacement"); ap.add_argument("--all", action="store_true")
    ap.add_argument("--jobs", type=int, default=1); ap.add_argument("--pool", nargs="+", default=[])
    a = ap.parse_args(argv); assert len(a.stream) <= 2, "one stream or two"
    with multiprocessing.Pool(a.jobs) as mp:
        got = mp.map(features, a.stream + a.pool, chunksize=1)
    n = len(a.stream)
    return 1 if compare(a.stream, got[:n], list(zip((Path(x).name for x in a.pool), got[n:])), a.all) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
