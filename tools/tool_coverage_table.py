#!/usr/bin/env python3
"""tool_coverage_table.py --card <dir>.. --night <dir> --logs <nightly log prefix> [--more <title>=<dir>..]: the table of docs/tool-coverage.md
(K60-299), from the json files of tools/tool_coverage.py and the "[features]" lines of one nightly's logs.

--card: streams that were decoded on the card bit-exact. --night: the nightly's streams. --more: a column each, for other kinds of streams.
Simulation: the suites that say so in their own "[features]" line (counted on the frames the RTL ran), where tb/features.py has
the tool; else, marked "~", the suites with a stream that has the tool somewhere: such a suite may have run other frames of it."""
import argparse
import collections
import glob
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tool_coverage as tc          # noqa: E402

# tool | regular expression on the rows of tool_coverage.py | RTL files | names of tb/features.py
T = """
Pictures
8 bit | frames: 8 bit | recon_top | bd8
10 bit | frames: 10 bit | recon_top | bd10
monochrome | frames: 4:0:0 | dec_top, fc_top |
superblocks of 64 | frames: 64 superblocks | tile_syntax |
superblocks of 128 | frames: 128 superblocks | tile_syntax | sb128
a side no multiple of 8 | frames: a side no multiple of 8 | dec_top, fc_plane |
an odd side | frames: an odd side | dec_top, fc_plane |
one tile | tiles 1x1 | tile_syntax |
2 or 3 tile columns | tiles [23]x\\d+ | tile_engines |
4 tile columns | tiles 4x\\d+ | tile_engines | tile_cols4
8 tile columns | tiles 8x\\d+ | tile_engines |
several tile rows | tiles \\d+x([2-9]\\|\\d\\d+) | tile_syntax | tile_rows
tile rows without tile columns | tiles 1x([2-9]\\|\\d\\d+) | tile_syntax |
Frame headers
key frame | frames: key | tile_syntax |
intra-only frame | frames: intra-only | tile_syntax |
switch frame | frames: switch | tile_syntax |
hidden frame shown later | shown again: (inter\\|switch\\|intra-only) | host |
key frame shown later (forward key frame) | shown again: key | host, cdf_store |
key frame that keeps references | frames: key frame that keeps references | host |
error resilient, key frames included | frames: error resilient | tile_syntax |
CDF update off | frames: CDF update off | msac, tile_syntax |
frame-end CDF update off | frames: frame-end CDF update off | cdf_save |
frame size override | frames: frame size override | host |
short reference signalling | frames: short reference signalling | host |
reduced transform set | frames: reduced_tx_set | blk_syntax |
several tile groups or higher layers (OBUs) | OBU: tile group.* | host |
still picture | frames, sequence allows: (still picture\\|reduced still header) | host |
Partitions
none, halves, quarters | partition \\d+ (NONE\\|H\\|V\\|SPLIT)$ | tile_syntax |
three-way (HORZ_A .. VERT_B) | partition \\d+ (HORZ\\|VERT)_[AB].* | tile_syntax |
four-way (HORZ_4, VERT_4) | partition \\d+ (HORZ\\|VERT)_4.* | tile_syntax |
blocks 128x64 and 64x128 | block, .*: (128x64\\|64x128) | blk_syntax |
Intra
directional, smooth, Paeth, DC | intra Y (?!filter\\|angle).* | ipred |
angle deltas | intra Y angle.* | ipred |
filter intra | intra Y filter intra | ipred | filter_intra
chroma from luma | intra UV CFL | cfl | cfl
palette, luma | palette Y, .* | pal_syntax, pal_ctx | palette
palette, chroma | palette UV, .* | pal_syntax, pal_ctx |
intra block copy | intra block copy: blocks | ibc_fetch, ibc_here | ibc
intra block copy, blocks below 8x8 | block, intra block copy: (4x4\\|4x8\\|8x4) | ibc_fetch, ibc_here |
Inter
single reference | inter mode .* | mc_filt, ref_fetch | inter_blocks
compound, average | compound average.* | mc_filt | average
compound, distance weights | compound distance.* | mc_filt | distance
compound, difference mask | compound difference-weighted.* | recon_top | diffwtd
compound, wedge | compound wedge: .* | recon_top | wedge
skip mode | compound mode skip mode | blk_syntax | skip_mode
compound NEAR_NEW, NEW_NEAR | compound mode (NEAR_NEW\\|NEW_NEAR) | mv_stack |
inter-intra, smooth | inter-intra smooth: .* | recon_top | ii_smooth
inter-intra, wedge | inter-intra wedge: .* | recon_top | ii_wedge
overlapped blocks | overlapped: .* | recon_top, mc_filt | obmc
local warp | local warp: .* | warp_setup, warp_strip | local_warp
local warp without a usable matrix | local warp without a usable matrix | warp_setup |
global motion block, rotation and zoom or affine | global motion block: .* | warp_setup, warp_strip | global_warp
affine global motion (reference parameters) | global motion of a reference: affine | warp_setup |
translation global motion (reference parameters) | global motion of a reference: translation | mv_stack |
scaled reference | scaled reference, .* | ref_fetch, mc_filt | scaled
motion field | frames: motion field | mf_band, mf_project | motion_field
filters: regular, smooth, sharp | block filter (regular\\|smooth\\|sharp) | mc_filt |
filters: another one across than down | block filter (regular\\|smooth\\|sharp)-.* | mc_filt |
filters: bilinear | block filter bilinear | mc_filt |
whole-sample vectors only | frames: integer vectors | mv_stack |
eighth-sample vectors | vectors: eighth | mc_filt |
Transform and quantiser
64-sample transforms | transform (intra\\|inter) \\w+ .*64.* | itx_unr | tx64
all 16 transform types | transform type .* | itx_unr |
transform size by tree | transform tree split.* | blk_syntax |
lossless | frames: lossless | itx2d | lossless
quantiser matrices | frames: quantiser matrices | qm_rom, recon_top |
delta q | superblocks with delta q on: (another quantiser\\|both) | blk_syntax | delta_q
delta deblocking level | superblocks with delta q on: (another deblocking level\\|both) | lf_edge, mi_store | delta_lf
quantiser offsets, DC or chroma | frames: quantiser offsets DC / chroma | recon_top |
Segmentation
segmentation | frames: segmentation | seg_band, blk_syntax | segment
temporal map update | frames: segmentation temporal update | seg_band | seg_temporal
feature: quantiser | segment feature: quantiser | recon_top |
feature: deblocking level | segment feature: deblock.* | lf_edge |
feature: reference, skip, global motion | segment feature: (reference\\|skip\\|global motion) | blk_syntax |
feature: lossless in some segments | segment feature: lossless in some | itx2d |
In-loop filters
deblocking | deblocking level.* | lf_stream, lf_edge | deblock
deblocking sharpness above 0 | deblocking sharpness [1-7] | lf_edge |
CDEF | CDEF 64x64 units filtered | cdef_stream | cdef
super-resolution | super-resolution denominator.* | sr_stream | superres
restoration, luma, Wiener | restoration units, Y: Wiener | lr_stream | wiener
restoration, luma, self-guided | restoration units, Y: self-guided | lr_sgr_eng | sgr
restoration, chroma, Wiener | restoration units, [UV]: Wiener | lr_stream |
restoration, chroma, self-guided | restoration units, [UV]: self-guided | lr_sgr_eng |
restoration, both kinds in a plane | restoration frames, [YUV]: switchable | lr_syntax |
restoration units of 64 or 128 | restoration unit size, .: (64\\|128) | lr_syntax |
"""


def find(rows, rx):
    """(streams, count) of the rows that match, over {stream: rows}"""
    n = k = 0
    for r in rows.values():
        c = sum(v[0] for name, v in r.items() if rx.fullmatch(name)); n += c > 0; k += c
    return n, k


def num(n):
    return f"{n / 1e6:.1f} M" if n >= 1e6 else f"{n / 1e3:.0f} k" if n >= 1e4 else str(n)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--card", nargs="+", required=True); ap.add_argument("--night", required=True); ap.add_argument("--logs", required=True); ap.add_argument("--more", nargs="*", default=[], metavar="TITLE=DIR")
    a = ap.parse_args(argv)
    def load(dirs): return {p: tc.rows(p) for d in dirs for p in sorted(glob.glob(d + "/*.json"))}
    card = load(a.card); more = {t: load([d]) for t, d in (m.split("=", 1) for m in a.more)}; assert all(more.values()), "an empty --more folder"
    night = {Path(p).stem: r for p, r in load([a.night]).items()}
    suites = collections.defaultdict(lambda: collections.defaultdict(collections.Counter))
    for f in glob.glob(a.logs + "*.log*"):
        lines = [] if f.endswith(".need") else [ln for ln in open(f, errors="replace") if "[features] {" in ln]
        for s, c in json.loads(lines[-1].split("[features] ", 1)[1]).items() if lines else ():
            suites[re.sub(r"\.log(\.\d+)?$", "", f[len(a.logs):])][s].update(c)
    assert card and night and suites, "nothing to count"
    print(f"{len(card)} card streams, {len(night)} nightly streams, {len(suites)} suites")
    print("| tool | RTL | in simulation (suites; examples) | on the card: clips / uses |" + "".join(f" {t}: clips / uses |" for t in more)); print("|---|---|---|---|" + "---|" * len(more))
    for ln in T.strip().splitlines():
        if "|" not in ln:
            print(f"| **{ln}** | | | |" + " |" * len(more)); continue
        tool, rx, rtl, short = (x.strip().replace("\0", "|") for x in ln.replace("\\|", "\0").split("|"))
        rx = re.compile(rx)
        if short:
            got = {s: sum(c.get(short, 0) for c in v.values()) for s, v in suites.items()}; mark = ""
        else:
            has = {s for s, r in night.items() if any(rx.fullmatch(k) for k in r)}; got = {s: len(has & set(v)) for s, v in suites.items()}; mark = "~"
        got = {s: n for s, n in got.items() if n}; best = sorted(got, key=lambda s: (-got[s], s))[:2]
        sim = f"{mark}{len(got)}: {', '.join(best)}" if got else "**none**"
        n, k = find(card, rx); cells = [tool, rtl, sim, f"{n} / {num(k)}" if n else "**0**"]
        for x in more.values():
            n, k = find(x, rx); cells.append(f"{n} / {num(k)}" if n else "-")
        print("| " + " | ".join(cells) + " |")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
