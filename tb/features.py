"""What a decoded frame exercises, counted from the syntax model's own records, and the check that a suite got what it is for.

count(n, s, h, decs) adds one frame (its header and its tile decoders after decode_tile) to a counter of rows and a dict of
value sets; tools/stream_features.py prints them for a whole stream. The benches call it through Need, for the frames the RTL
RAN AND WAS COMPARED ON only: a frame outside TS_FRAMES or one the build cannot take is decoded by the model alone and
proves nothing (AV1-27: dec_host_inter_ibc passed for weeks without one block copy).

TS_NEED="palette:10,obmc:5,.." is what a suite must bring; the names are in SHORT below. "stream/name:n" (test4592.obu/ibc:1) asks it of
one stream of the run. A run with less fails, and says how much there was. Every run prints a line "[features] {..}" with what it
had; a suite in several processes (runsh of tools/nightly.sh) is judged on the sum of those lines by

    python tb/features.py "<needs>" <log>...

A unit bench has no stream; what it must have done is asked of the counters in its own OK line: OK_NEED="changed:3000,by_lr:100" on a
suite of tools/nightly.sh (python tb/features.py --ok "<needs>" <log>..).

A count says that a tool was used, not that a fault in it would be seen: that takes a deliberate fault (docs/mutation-survey.md)."""
import collections
import json
import os
import re
import sys

import tile_model as tm

T = tm.T
FT = ("key", "inter", "intra-only", "switch")
LR = ("none", "Wiener", "self-guided", "switchable")
UNIT = {tm.RESTORE_NONE: "none", tm.RESTORE_WIENER: "Wiener", tm.RESTORE_SGRPROJ: "self-guided"}
MODES = ("DC", "V", "H", "D45", "D135", "D113", "D157", "D203", "D67", "SMOOTH", "SMOOTH_V", "SMOOTH_H", "PAETH", "CFL")
COMPOUND = {tm.COMPOUND_WEDGE: "wedge", tm.COMPOUND_DIFFWTD: "difference-weighted", tm.COMPOUND_AVERAGE: "average", tm.COMPOUND_DISTANCE: "distance"}

# the names of TS_NEED: the rows each one adds up
SHORT = {
    "frames": ["frames"], "inter": ["frames: inter", "frames: switch"], "inter_blocks": ["blocks: inter"], "bd8": ["frames: 8 bit"], "bd10": ["frames: 10 bit"], "sb128": ["frames: 128 superblocks"],
    "palette": ["intra: palette Y", "intra: palette UV"], "cfl": ["intra UV CFL"], "filter_intra": ["intra: filter intra"],
    "ibc": ["blocks: intra block copy"], "ibc_half": ["intra block copy: half-sample chroma"],
    "tx64": [f"transform {p} {s}" for p in ("Y", "UV") for s in ("64x64", "32x64", "64x32", "16x64", "64x16")],
    "qmatrix": ["transform blocks with a quantiser matrix"], "qm_level": ["quantiser matrix of another level than the block before"],
    "qm_tiny": ["quantiser matrix of another place, 4x4 of one coefficient / an empty block / 4x4 of one"], "lossless": ["frames: lossless"], "delta_q": ["frames: delta q"], "delta_lf": ["frames: delta lf"],
    "segment": ["blocks in a segment above 0"], "seg_temporal": ["frames: segmentation temporal update"],
    "superres": ["frames: super-resolution"], "scaled": ["inter: scaled reference"], "scaled128": ["inter: scaled reference, 128x128"], "scaled128c": ["inter: scaled reference, 128x128 compound"], "deblock": ["deblocking frames, Y"], "cdef": ["CDEF 64x64 units filtered"],
    "cdef_skip": ["CDEF 64x64 units skipped"], "wiener": [f"restoration units, {p}: Wiener" for p in "YUV"], "sgr": [f"restoration units, {p}: self-guided" for p in "YUV"],
    "restored": [f"restoration units, {p}: {t}" for p in "YUV" for t in ("Wiener", "self-guided")], "lr_rows17": ["restoration frames above 16 rows of 64 lines"],
    "compound": ["inter: compound"], "average": ["compound: average"], "distance": ["compound: distance"], "wedge": ["inter: wedge"],
    "diffwtd": ["inter: diff0", "inter: diff1"], "ii_smooth": ["inter: ii_smooth"], "ii_wedge": ["inter: ii_wedge"], "obmc": ["inter: obmc"],
    "local_warp": ["inter: local warp"], "global_warp": ["inter: global motion block"], "skip_mode": ["inter: skip mode"], "motion_field": ["frames: motion field"],
    "tile_cols": ["frames of several tile columns"], "tile_cols4": ["frames of four or more tile columns"], "tile_rows": ["frames of several tile rows"]}
# what a bench measures on the RTL itself and adds with note(); where one does not measure it, a need of it is not met
MEASURED = {
    "wait_band": "clocks a tile engine stood before a superblock whose band of the motion field or segment map was not in",
    "wait_palslot": "clocks a block with a palette waited for a free colour-map slot",
    "wait_state": "clocks reconstruction was held by the full queue of the frame-state writer",
    "cache_hits": "lines the reference caches delivered without the memory, each compared with it (REF_CACHE)",
    "fold_hits": "of cache_hits, those with the caches' index for strides that are multiples of 512 bytes",
    "wait_ibc": "clocks an intra block copy waited for its source's rows to reach DRAM",
    "late": "clocks lost to tile bytes that came late (needs TS_PERF_RECON=1)",
    "reshown": "pictures shown again by show_existing_frame (model-free runs of test_dec_top)",
    "rec_full": "clocks a transform record waited because the deep store's extension memory had no room for a whole record (ev_store)",
    "rec_x1": "block records with one extension word", "rec_x2": "block records with two", "rec_x3": "block records with three", "rec_x4": "block records with four",
    "lr_ahead": "restoration records the engines wrote 16 rows of 64 lines or more ahead of the one luma's filter looks at (BUG-76)",
    "palpairs": "tile pairs of one engine with palette blocks in both"}
# corners of the header and of the picture's edge, for the suites made for them (dec_top_edge): not rows of tools/stream_features.py, which another decoder counts too
CORNERS = {
    "qm15": "transform blocks at quantiser-matrix level 15 (no matrix) in a frame with matrices", "qm_identity": "transform blocks with a one- or two-dimensional identity at a matrix level below 15",
    "tx16x64": "transform blocks of 16x64 and 64x16", "below_left_past": "directional predictions whose below-left samples go past the picture's last row",
    "edge_past": "directional predictions off the axes with the edge filter on and a block past the picture's last column or row", "deblock_v_not_u": "frames deblocked in V and not in U",
    "sb128_low": "frames of 128 superblocks with blocks in a lower half"}
# the rows of filters a bench does not run or compare
NOT_COMPARED = {"lr": (), "recon": ("deblocking", "CDEF", "restoration", "frames: super-resolution"), "syntax": ("deblocking", "CDEF 64", "frames: super-resolution")}


def count(n, s, h, decs):
    """One frame into n (row -> count) and s (row -> set of values)."""
    n["frames"] += 1; n[f"frames: {FT[h.frame_type]}"] += 1; n["frames hidden"] += not h.show_frame
    s["picture size"].add(f"{h.UpscaledWidth}x{h.FrameHeight}"); s["bit depth"].add(h.BitDepth); s["layout"].add(h.layout)
    s["superblock"].add(128 if h.use_128x128_superblock else 64); s["tile columns x rows"].add(f"{h.TileCols}x{h.TileRows}")
    n[f"frames: {h.BitDepth} bit"] += 1; n["frames: 128 superblocks"] += bool(h.use_128x128_superblock)
    n["frames of several tile columns"] += h.TileCols > 1; n["frames of four or more tile columns"] += h.TileCols > 3; n["frames of several tile rows"] += h.TileRows > 1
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
    n["deblocking frames, Y"] += on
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
    n["restoration frames above 16 rows of 64 lines"] += any(h.FrameRestorationType[:h.NumPlanes]) and h.FrameHeight > 1024
    for q in h.FeatureEnabled:
        if h.segmentation_enabled:
            s["segmentation features"].update(i for i, e in enumerate(q) if e)
    for dec in decs:
        for (p, _, _), t in dec.LrType.items():
            n[f"restoration units, {'YUV'[p]}: {UNIT.get(t, t)}"] += 1
        for (pl, size, ty, qm), k in dec.tx_count.items():
            pl = "UV" if pl else "Y"
            n[f"transform {pl} {T.Tx_Width[size]}x{T.Tx_Height[size]}"] += k; n[f"transform type {ty}"] += k; n["transform blocks with a quantiser matrix"] += k * qm
        q = getattr(dec, "qm_seq", {})
        for name, k in (("quantiser matrix of another level than the block before", "level"), ("quantiser matrix of another place than the block before", "place"),
                        ("quantiser matrix of another place, 4x4 of one coefficient / an empty block / 4x4 of one", "tiny")):
            n[name] += q.get(k, 0) if q else 0
        for b in dec.blocks:
            block(n, s, h, b)


def corners(h, decs):
    n = collections.Counter()
    for dec in decs:
        for (chroma, size, ty, _), k in dec.tx_count.items():
            lv = {h.qm_u, h.qm_v} if chroma else {h.qm_y}
            if h.using_qmatrix and ty != "WHT":
                n["qm15"] += k * (lv == {15}); n["qm_identity"] += k * (ty >= tm.IDTX and 15 not in lv)
            n["tx16x64"] += k * ({T.Tx_Width[size], T.Tx_Height[size]} == {16, 64})
        n.update(getattr(dec, "edge_count", {}))
    lv = h.loop_filter_level
    n["deblock_v_not_u"] += bool((lv[0] or lv[1]) and lv[3] and not lv[2])
    n["sb128_low"] += bool(h.use_128x128_superblock and any(b["r"] & 16 for dec in decs for b in dec.blocks))
    return n


def scaled(h, ref):
    return (h.RefUpscaledWidths[ref], h.RefFrameHeights[ref]) != (h.FrameWidth, h.FrameHeight)


def has_chroma(h, r, c, w4, h4):
    """HasChroma of the specification (5.11.5): with subsampling only the last block of an 8x8 carries its chroma."""
    return h.NumPlanes > 1 and bool((r & 1 or not h4 & 1 or not h.subsampling_y) and (c & 1 or not w4 & 1 or not h.subsampling_x))


def block(n, s, h, b):
    n["blocks"] += 1; n["blocks skipped"] += bool(b["skip"])
    w4, h4 = T.Num_4x4_Blocks_Wide[b["size"]], T.Num_4x4_Blocks_High[b["size"]]
    n[f"block size {4 * w4}x{4 * h4}"] += 1; s["segments used"].add(b["seg"]); n["blocks in a segment above 0"] += b["seg"] > 0
    chroma = has_chroma(h, b["r"], b["c"], w4, h4)
    if b["intrabc"]:
        n["blocks: intra block copy"] += 1
        n["intra block copy: half-sample chroma"] += bool(chroma and h.subsampling_x and b["mv"][1] & 15)
        return
    if not b["inter"]:
        n["blocks: intra"] += 1; n[f"intra Y {MODES[b['ymode']]}"] += 1; n["intra: angle delta"] += bool(b["angle"][0])
        n["intra: filter intra"] += bool(b["fi"]); n["intra: palette Y"] += bool(b["pal"][0]); n["intra: palette UV"] += bool(b["pal"][1])
        if chroma:                                                              # without chroma the record says DC, which is no mode of this block
            n[f"intra UV {MODES[b['uvmode']]}"] += 1
        return
    n["blocks: inter"] += 1; n[f"inter: reference {b['ref'][0]} first"] += 1
    if b["ref"][1] > 0:
        n["inter: compound"] += 1; n[f"inter: compound with {b['ref'][1]}"] += 1
        n[f"compound: {COMPOUND.get(b['compound_type'], b['compound_type'])}"] += 1
    for k in tm.mask_kinds(b):
        n[f"inter: {k}"] += 1
    refs = [r for r in b["ref"] if r > 0]
    n["inter: local warp"] += b["ls"] is not None; n["inter: skip mode"] += bool(b["skip_mode"]); n["inter: scaled reference"] += any(scaled(h, r) for r in refs)
    if w4 == h4 == 32 and any(scaled(h, r) for r in refs):
        n["inter: scaled reference, 128x128"] += 1; n["inter: scaled reference, 128x128 compound"] += len(refs) > 1
    # predicted through the warp filter unless its shear is out of range (setup_shear), which is not looked at here
    n["inter: global motion block"] += bool(b["ls"] is None and min(w4, h4) >= 2 and not h.force_integer_mv and b["ymode"] in (tm.GLOBALMV, tm.GLOBAL_GLOBALMV)
                                            and any(h.GmType[r] > tm.TRANSLATION and not scaled(h, r) for r in refs))
    s["block filters (Y, X)"].add(tuple(b["interp"]))
    n["inter: fractional vector"] += any(v & 7 for m in b["mvs"] for v in m)


def parse(text):
    """"[stream/]name:n,.." -> [(stream or "", name, n)]; an unknown name or a need of nothing is an error, not a need met."""
    out = []
    for e in filter(None, text.split(",")):
        m = re.fullmatch(r"(?:([^/:]+)/)?(\w+):(\d+)", e)
        assert m and m[2] in {**SHORT, **MEASURED, **CORNERS} and int(m[3]) > 0, f"TS_NEED: '{e}' is not [stream/]name:n with n > 0 and a name of {' '.join([*SHORT, *MEASURED, *CORNERS])}"
        out.append((m[1] or "", m[2], int(m[3])))
    return out


def short_of(got, needs):
    """got: {stream: {name: count}}. The needs not met, as text."""
    out = []
    for stream, name, n in needs:
        have = sum(c.get(name, 0) for k, c in got.items() if stream in ("", k))
        if have < n:
            out.append(f"{stream + '/' if stream else ''}{name} {have} of {n}")
    return out


class Need:
    """A bench's account of the frames its RTL ran: add() behind each comparison, close() before the OK line. stage: how far
    the bench compares (NOT_COMPARED)."""
    def __init__(self, stage="lr"):
        self.drop = NOT_COMPARED[stage]; self.got = {}
        self.needs = parse(os.environ.get("TS_NEED", ""))

    def add(self, stream, h, decs):
        n = collections.Counter(); count(n, collections.defaultdict(set), h, decs)
        for name, rows in SHORT.items():
            self.note(stream, name, sum(n[r] for r in rows if not r.startswith(self.drop)))
        for name, k in corners(h, decs).items():
            self.note(stream, name, 0 if self.drop and name == "deblock_v_not_u" else k)

    def note(self, stream, name, k):
        """k more of a name that is not in the stream but in what the RTL did (MEASURED)."""
        assert name in SHORT or name in MEASURED or name in CORNERS, name
        self.got.setdefault(stream, collections.Counter())[name] += k

    def close(self, log):
        log("[features] " + json.dumps({k: {a: b for a, b in c.items() if b} for k, c in self.got.items()}))
        if os.environ.get("TS_NEED_SUM") != "1":                     # a shard sees a part of the suite: runsh adds up
            missing = short_of(self.got, self.needs)
            assert not missing, f"TS_NEED: on the frames the RTL ran there were only: {', '.join(missing)}"


def ok_line(text, *paths):
    """OK_NEED: the needs against the numbers 'name': n of the log's last OK line; of several logs (shards) the sum."""
    got = collections.Counter()
    for path in paths:
        with open(path, errors="replace") as fh:
            lines = [ln for ln in fh if "OK: {" in ln]
        got.update({k: int(v) for k, v in re.findall(r"'(\w+)': (\d+)\b", lines[-1] if lines else "")})
    needs = [e.split(":") for e in text.split(",")]
    assert all(len(e) == 2 and int(e[1]) > 0 for e in needs), f"OK_NEED: {text}"
    missing = [f"{k} {got.get(k, 'not counted')} of {v}" for k, v in needs if got.get(k, 0) < int(v)]
    if missing:
        print(f"%Error: OK_NEED: the bench did only: {', '.join(missing)}")
    return bool(missing)


def main(argv):
    if argv[0] == "--ok":
        return ok_line(argv[1], *argv[2:])
    needs, got = parse(argv[0]), {}
    assert needs and argv[1:], "features.py <needs> <log>..."
    for path in argv[1:]:
        with open(path, errors="replace") as fh:
            lines = [ln for ln in fh if "[features] {" in ln]
        assert lines, f"{path}: no [features] line"
        for k, c in json.loads(lines[-1].split("[features] ", 1)[1]).items():
            got.setdefault(k, collections.Counter()).update(c)
    missing = short_of(got, needs)
    if missing:
        print(f"%Error: TS_NEED: on the frames the RTL ran there were only: {', '.join(missing)}")
    return bool(missing)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
