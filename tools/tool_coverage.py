#!/usr/bin/env python3
"""tool_coverage.py: which AV1 coding tools a set of streams uses, counted by dav1d with tools/toolcov's hooks (K60-299).

    tool_coverage.py build <dir>                      dav1d with the hooks in <dir> (from bootstrap.sh's clone in the main checkout)
    tool_coverage.py count --dav1d <dir> --out <dir> [--jobs N] <stream>...     one <name>.json a stream; one already there is kept
    tool_coverage.py rows <json>...                   every row, summed: streams | frames | count
    tool_coverage.py where <row prefix> <json>...     the streams that have it

tools/stream_features.py does the same with the syntax model of the benches (27 to 60 s a 4K frame, and more detail about what the
RTL computes); this one takes a 60-frame 4K clip in seconds, and counts block sizes, partitions, modes, vectors and transform
types as well. With TOOLCOV_FRAMES=<file> set, that dav1d writes a line a frame: how much of it is predicted from a picture of another size.
The rows both have are compared in `tool_coverage.py selftest --dav1d <dir> <stream>...`.
A count says that a tool was used, not that a fault in it would be seen. A stream that dav1d does not decode completely
fails: a part of a census is not one."""
import argparse
import collections
import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REV = "bf5a8792744ee78c977dfb16503f9156dde6401d"          # the revision tools/dav1d_trace_patch.py is written for
BS = "128x128 128x64 64x128 64x64 64x32 64x16 32x64 32x32 32x16 32x8 16x64 16x32 16x16 16x8 16x4 8x32 8x16 8x8 8x4 4x16 4x8 4x4".split()
TX = "4x4 8x8 16x16 32x32 64x64 4x8 8x4 8x16 16x8 16x32 32x16 32x64 64x32 4x16 16x4 8x32 32x8 16x64 64x16".split()
TT = ("DCT_DCT ADST_DCT DCT_ADST ADST_ADST FLIPADST_DCT DCT_FLIPADST FLIPADST_FLIPADST ADST_FLIPADST FLIPADST_ADST IDTX V_DCT H_DCT V_ADST H_ADST "
      "V_FLIPADST H_FLIPADST WHT_WHT").split()
MODE = "DC V H D45 D135 D113 D157 D203 D67 SMOOTH SMOOTH_V SMOOTH_H PAETH CFL".split()          # luma 13 is filter-intra
PART = "NONE H V SPLIT HORZ_A HORZ_B VERT_A VERT_B HORZ_4 VERT_4".split()
FLAGS = ["hidden", "error resilient", "CDF update off", "frame-end CDF update off", "screen content tools", "integer vectors", "frame size override",
         "no primary reference", "intra block copy allowed", "short reference signalling", "high-precision vectors", "switchable motion mode", "motion field",
         "compound allowed", "skip mode", "warp allowed", "reduced_tx_set", "lossless", "quantiser matrices", "segmentation", "segmentation map update",
         "segmentation temporal update", "segmentation data update", "segment id before skip", "delta q", "delta lf", "delta lf multi",
         "deblocking deltas on", "film grain", "uniform tiles", "quantiser offsets DC / chroma", "quantiser offsets U and V differ", "a side no multiple of 8", "an odd side",
         "key frame that keeps references", "context tile not 0", "render size differs"]
SEQ = ["still picture", "reduced still header", "filter intra", "intra edge filter", "inter-intra", "masked compound", "warped motion", "dual filter", "order hint",
       "distance compound", "motion field", "super-resolution", "CDEF", "restoration", "film grain", "several operating points", "timing info",
       "decoder model", "frame ids", "separate U V delta q", "full range"]
FILT = "regular regular-smooth regular-sharp sharp-regular sharp-smooth sharp smooth-regular smooth smooth-sharp bilinear".split()      # horizontal-vertical
KIND = ("intra in an intra frame", "intra in an inter frame", "inter", "intra block copy")
COMP = ("-", "distance", "average", "difference-weighted", "wedge")
OBU = {1: "sequence header", 2: "temporal delimiter", 3: "frame header", 4: "tile group", 5: "metadata", 6: "frame", 7: "redundant frame header", 8: "tile list", 15: "padding"}
SIZE8 = lambda i: f"{'larger' if i > 8 else 'smaller' if i < 8 else 'about the same width'}, {i}/8 of the width"

# group of toolcov.h -> name of a row, from the index
NAME = {
    "obu": lambda i: f"OBU: {OBU.get(i & 31, i & 31)}" + (", a higher layer" if i > 31 else ""),
    "shown_again": lambda i: "shown again: " + ("key", "inter", "intra-only", "switch")[i],
    "frame": lambda i: f"frames: {i} bit" if i < 32 else "frames: " + (("4:0:0", "4:2:0", "4:2:2", "4:4:4")[i - 32] if i < 64 else f"{128 if i & 1 else 64} superblocks"),
    "frame_type": lambda i: "frames: " + ("key", "inter", "intra-only", "switch")[i], "flag": lambda i: "frames: " + FLAGS[i], "seq": lambda i: "frames, sequence allows: " + SEQ[i],
    "level": lambda i: f"level {i % 512 // 10}.{i % 10}{' high tier' if i >= 512 else ''}", "tiles": lambda i: f"tiles {i >> 6}x{i & 63}",
    "superres": lambda i: f"super-resolution denominator {i}", "ref_scale": lambda i: "reference of another size: " + SIZE8(i),
    "seg_feature": lambda i: "segment feature: " + ("quantiser", "deblock Y vertical", "deblock Y horizontal", "deblock U", "deblock V", "reference", "skip", "global motion", "lossless in some")[i],
    "filter_mode": lambda i: "frame filter: " + ("regular", "smooth", "sharp", "bilinear", "by block")[i], "tx_mode": lambda i: "transform mode: " + ("4x4 only", "largest", "by block")[i],
    "gm_type": lambda i: "global motion of a reference: " + {0: "none", 1: "translation", 2: "rotation and zoom", 3: "affine", 8: "shear out of range"}[i],
    "qm_level": lambda i: f"quantiser matrix level {'YUV'[i >> 4]} {i & 15}", "base_q": lambda i: f"base quantiser {i // 32 * 32}..{i // 32 * 32 + 31}" if i else "base quantiser 0",
    "lf_level": lambda i: f"deblocking level {('Y vertical', 'Y horizontal', 'U', 'V')[i >> 6]} {(i & 63) // 16 * 16}..{(i & 63) // 16 * 16 + 15}",
    "lf_sharp": lambda i: f"deblocking sharpness {i}", "cdef_damping": lambda i: f"CDEF damping {i}", "cdef_strengths": lambda i: f"CDEF strengths a frame {i}",
    "cdef_y": lambda i: f"CDEF Y primary {i >> 2}", "cdef_uv": lambda i: f"CDEF UV primary {i >> 2}", "cdef_unit": lambda i: "CDEF 64x64 units " + ("skipped", "filtered")[i],
    "lr_frame": lambda i: f"restoration frames, {'YUV'[i >> 2]}: {('none', 'switchable', 'Wiener', 'self-guided')[i & 3]}",
    "lr_unit_size": lambda i: f"restoration unit size, {'YUV'[i >> 4]}: {1 << (i & 15)}", "lr_unit": lambda i: f"restoration units, {'YUV'[i >> 2]}: {('none', '?', 'Wiener', 'self-guided')[i & 3]}",
    "sgr_set": lambda i: f"self-guided parameter set {i}",
    "partition": lambda i: f"partition {128 >> ((i & 127) >> 4)} {PART[i & 15]}" + (" at the picture's edge" if i > 127 else ""),
    "block": lambda i: f"block, {KIND[i >> 5]}: {BS[i & 31]}", "skip": lambda i: ("blocks not skipped", "blocks skipped")[i], "segment": lambda i: f"blocks in segment {i}",
    "dq_sb": lambda i: "superblocks with delta q on: " + ("no change", "another quantiser", "another deblocking level", "both")[i],
    "y_mode": lambda i: f"intra Y {MODE[i] if i < 13 else 'filter intra'}", "y_angle": lambda i: f"intra Y angle {MODE[i >> 3]}{(i & 7) - 3:+d}", "uv_mode": lambda i: f"intra UV {MODE[i]}",
    "uv_angle": lambda i: f"intra UV angle {MODE[i >> 3]}{(i & 7) - 3:+d}", "cfl": lambda i: f"chroma from luma: {BS[i]}", "pal_y": lambda i: f"palette Y, {i} colours", "pal_uv": lambda i: f"palette UV, {i} colours",
    "pal_block": lambda i: f"palette Y: {BS[i]}", "filter_intra": lambda i: "filter intra " + ("DC", "V", "H", "D157", "PAETH")[i], "ibc": lambda i: "intra block copy: " + ("blocks", "half-sample chroma")[i],
    "ref": lambda i: f"inter: reference {i + 1} first", "ref_pair": lambda i: f"compound references {(i >> 3) + 1}+{(i & 7) + 1}",
    "mode1": lambda i: "inter mode " + ("NEARESTMV", "NEARMV", "GLOBALMV", "NEWMV")[i],
    "mode2": lambda i: "compound mode " + {15: "skip mode"}.get(i, ("NEAREST_NEAREST NEAR_NEAR NEAREST_NEW NEW_NEAREST NEAR_NEW NEW_NEAR GLOBAL_GLOBAL NEW_NEW".split() + 8 * ["?"])[i]),
    "drl": lambda i: f"vector candidate {i}", "compound": lambda i: f"compound {COMP[i >> 5]}: {BS[i & 31]}",
    "wedge": lambda i: f"compound wedge {i & 15}, sign {i >> 4}" if i < 32 else f"inter-intra wedge {i - 32}" if i < 64 else f"difference-weighted mask {i - 64}",
    "ii": lambda i: f"inter-intra {('-', 'smooth', 'wedge')[i >> 2]} {('DC', 'V', 'H', 'SMOOTH')[i & 3]}", "ii_block": lambda i: f"inter-intra {('smooth', 'wedge')[i >> 5]}: {BS[i & 31]}",
    "motion": lambda i: ("local warp without a usable matrix", "local warp with a usable matrix")[i - 96] if i >= 96 else f"{('-', 'overlapped', 'local warp')[i >> 5]}: {BS[i & 31]}",
    "gm_block": lambda i: f"global motion block: {BS[i]}", "scaled_block": lambda i: f"scaled reference, {('single', 'compound')[i >> 5]}: {BS[i & 31]}", "filter2d": lambda i: f"block filter {FILT[i]}",
    "mv_frac": lambda i: "vectors: " + ("whole", "half", "quarter", "eighth")[i], "mv_size": lambda i: f"vectors below {1 << i} samples", "mv_out": lambda i: "vectors: block " + ("partly", "wholly")[i] + " outside the picture",
    "small_chroma": lambda i: f"chroma of a small inter block: {BS[i]}",
    "tx_intra": lambda i: f"transform intra {('Y', 'UV')[i >> 5]} {TX[i & 31]}", "tx_inter": lambda i: f"transform inter {('Y', 'UV')[i >> 5]} {TX[i & 31]}",
    "tx_type": lambda i: f"transform type {('Y', 'UV')[i >> 5]} {TT[i & 31]}", "tx_size_type": lambda i: f"transform {TX[i >> 5]} {TT[i & 31]}", "tx_zero": lambda i: f"transform blocks without coefficients, {('Y', 'UV')[i]}",
    "tx_qm": lambda i: f"transform with a quantiser matrix {TX[i]}", "tx_split": lambda i: f"transform tree split: {BS[i]}"}


def rows(path):
    """{row: (count, frames)} of one stream's json. Rows that take in several cells keep the largest frame count of one: a lower limit."""
    d = json.loads(Path(path).read_text()); out = {"frames": (d["frames"], d["frames"])}
    for w, h, coded, n in d["sizes"]:
        out[f"picture {w}x{h}" + (f" coded {coded} wide" if coded != w else "")] = (n, n)
    for g, name in NAME.items():
        for i, (n, f) in d[g].items():
            k = name(int(i)); a, b = out.get(k, (0, 0)); out[k] = (a + n, max(b, f))
    return out


def total(paths):
    """{row: [streams, frames, count]}"""
    out = collections.defaultdict(lambda: [0, 0, 0])
    for p in paths:
        for k, (n, f) in rows(p).items():
            t = out[k]; t[0] += 1; t[1] += f; t[2] += n
    return out


def build(to):
    to = Path(to).resolve(); assert not to.exists(), f"{to} exists"
    common = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--path-format=absolute", "--git-common-dir"], check=True, capture_output=True, text=True).stdout.strip()
    source = Path(common).parent / "third_party/dav1d"                   # bootstrap.sh's clone; a worktree has none of its own
    subprocess.run(["git", "clone", "-q", str(source), str(to)], check=True)
    subprocess.run(["git", "-C", str(to), "-c", "advice.detachedHead=false", "checkout", "-q", REV], check=True)
    subprocess.run([sys.executable, str(ROOT / "tools/toolcov/patch.py"), str(to)], check=True)
    subprocess.run(["meson", "setup", str(to / "build"), str(to), "--buildtype=release", "--default-library=static", "-Denable_tests=false"], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["ninja", "-C", str(to / "build"), "-j8"], check=True, stdout=subprocess.DEVNULL)


def count(job):
    dav1d, stream, out = job; out = Path(out); part = out.with_suffix(".part")
    if out.exists():
        return f"kept {out.name}"
    part.unlink(missing_ok=True)
    r = subprocess.run([str(Path(dav1d) / "build/tools/dav1d"), "-q", "-i", str(stream), "--threads", "1", "--filmgrain", "0", "--muxer", "null", "-o", os.devnull],
                       env={**os.environ, "TOOLCOV_OUT": str(part)}, capture_output=True, text=True)
    said = [ln for ln in r.stderr.splitlines() if ln.strip() and "ITU-T T.35 metadata" not in ln]      # Argon has broken metadata on purpose; the pictures are not touched
    if r.returncode or said or not part.exists():
        return f"FAILED {stream}: rc={r.returncode} {' '.join(said)[:300]}"
    d = json.loads(part.read_text()); headers = sum(n for k, (n, _) in d["obu"].items() if int(k) & 31 in (3, 6)) - sum(n for n, _ in d["shown_again"].values())
    if not d["frames"] or d["frames"] != headers:                      # every frame header that is not a picture shown again
        return f"FAILED {stream}: {d['frames']} frames decoded of {headers}"
    part.rename(out); return f"ok {out.name}"


def as_features(r):
    """The rows of tb/features.py that both counters have, from this one's."""
    def add(*starts): return sum(n for k, (n, _) in r.items() if k.startswith(starts))
    out = {k: r.get(k, (0, 0))[0] for k in ("frames", "frames: key", "frames: inter", "frames: 8 bit", "frames: 10 bit", "frames: 128 superblocks", "frames: error resilient", "frames: reduced_tx_set",
                                            "frames: delta q", "frames: delta lf", "frames: lossless", "frames: segmentation", "frames: motion field", "frames: skip mode", "blocks skipped",
                                            "CDEF 64x64 units skipped", "CDEF 64x64 units filtered")}
    out["frames: super-resolution"] = add("super-resolution denominator"); out["blocks"] = add("block, ")
    for s in BS: out[f"block size {s}"] = sum(r.get(f"block, {k}: {s}", (0, 0))[0] for k in KIND)
    out["blocks: intra"] = add("block, intra in"); out["blocks: inter"] = add("block, inter:"); out["blocks: intra block copy"] = add("block, intra block copy")
    for m in MODE[1:13]: out[f"intra Y {m}"] = r.get(f"intra Y {m}", (0, 0))[0]
    for m in MODE: out[f"intra UV {m}"] = r.get(f"intra UV {m}", (0, 0))[0]
    out["intra Y DC"] = add("intra Y DC", "intra Y filter intra"); out["intra: filter intra"] = add("intra Y filter intra"); out["intra: angle delta"] = add("intra Y angle")
    out["intra: palette Y"] = add("palette Y,"); out["intra: palette UV"] = add("palette UV,")
    for i in range(1, 8): out[f"inter: reference {i} first"] = add(f"inter: reference {i} first")
    out["inter: compound"] = add(*(f"compound {c}:" for c in COMP[1:]))
    for c in COMP[1:]: out[f"compound: {c}"] = add(f"compound {c}:")
    out["inter: ii_smooth"] = add("inter-intra smooth:"); out["inter: ii_wedge"] = add("inter-intra wedge:"); out["inter: obmc"] = add("overlapped:")
    out["inter: skip mode"] = add("compound mode skip mode"); out["inter: scaled reference"] = add("scaled reference,"); out["inter: global motion block"] = add("global motion block:")
    for p in ("Y", "UV"):
        for s in TX: out[f"transform {p} {s}"] = r.get(f"transform intra {p} {s}", (0, 0))[0] + r.get(f"transform inter {p} {s}", (0, 0))[0]
    for p in "YUV":
        for t in ("none", "Wiener", "self-guided"): out[f"restoration units, {p}: {t}"] = add(f"restoration units, {p}: {t}")
    return out


def selftest(dav1d, streams, tmp):
    """The two counters on the same streams: every row both have, equal."""
    import stream_features as sf
    bad = compared = nonzero = 0
    for s in streams:
        out = Path(tmp) / (Path(s).name + ".json"); msg = count((dav1d, s, out)); assert msg.startswith("ok"), msg
        mine, model = as_features(rows(out)), sf.features(s)[0]
        for k, v in mine.items():
            compared += 1; nonzero += v > 0
            if v != model.get(k, 0):
                bad += 1; print(f"{Path(s).name}: {k}: dav1d {v}, model {model.get(k, 0)}")
    print(f"{'%Error' if bad or not nonzero else 'OK'}: {{'compared': {compared}, 'above_zero': {nonzero}, 'different': {bad}}}")
    return bool(bad or not nonzero)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", choices=("build", "count", "rows", "where", "selftest")); ap.add_argument("arg", nargs="+")
    ap.add_argument("--dav1d"); ap.add_argument("--out", default="."); ap.add_argument("--jobs", type=int, default=1)
    a = ap.parse_args(argv)
    if a.what == "build":
        build(a.arg[0]); return 0
    if a.what == "selftest":
        with tempfile.TemporaryDirectory() as tmp:
            return selftest(a.dav1d, a.arg, tmp)
    if a.what == "count":
        names = [Path(s).name for s in a.arg]; assert len(set(names)) == len(names), "two streams of one name"
        Path(a.out).mkdir(parents=True, exist_ok=True)
        with multiprocessing.Pool(a.jobs) as pool:
            got = list(pool.imap_unordered(count, [(a.dav1d, s, Path(a.out) / (Path(s).name + ".json")) for s in a.arg]))
        bad = [m for m in got if m.startswith("FAILED")]
        print(*bad, f"{len(got) - len(bad)} of {len(got)} streams counted", sep="\n")
        return bool(bad)
    if a.what == "where":
        for p in a.arg[1:]:
            for k, (n, f) in rows(p).items():
                if k.startswith(a.arg[0]): print(f"{Path(p).stem} | {k} | {f} frames | {n}")
        return 0
    for k, (s, f, n) in sorted(total(a.arg).items()):
        print(f"{k} | {s} | {f} | {n}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
