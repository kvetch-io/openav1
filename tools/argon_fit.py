#!/usr/bin/env python3
"""argon_fit.py [--fbx 12] [--fby 12] [--cols 8] [--list FILE] [--dav1d BIN] [--jobs N] <stream.obu | stream.ivf | folder> ...
Which streams an image takes from the first frame to the last, read from the headers alone (no card): one line per stream, "fits"
or the first frame that does not and why. The limits are HostDecoder.window_ok's, the test tools/host/decode.py makes per frame;
the defaults are those of the 4K image (pictures to 4096x4096, 8 tile columns, 128x128 superblocks). --list writes the paths
that fit, one a line, for bin/ctc_card.sh --out <dir> $(cat FILE). With --dav1d each stream that fits is also decoded by dav1d, and
is left out when its output is not the size of the pictures the parser calls shown: there would be nothing to compare with. A stream that fits can still fail on the card: that is what
the run is for."""
import argparse
import collections
import multiprocessing
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "tb"), str(ROOT / "tools/host")]          # not tools/: it has a decode.py of its own
import obu_parser as op                                                  # noqa: E402
from decode import frame_bytes                                           # noqa: E402
from host_regs import HostDecoder                                        # noqa: E402


def why(h, cols, fbx, fby, te):
    """The limit a frame breaks, in words ('' = none). The words follow window_ok; fit() checks that the two agree."""
    if h.BitDepth not in (8, 10): return f"{h.BitDepth} bit"
    if h.NumPlanes > 1 and not (h.subsampling_x and h.subsampling_y): return "4:4:4" if not h.subsampling_x else "4:2:2"
    if cols > te: return f"more than {te} tile columns"
    if h.UpscaledWidth > 1 << fbx: return f"wider than {1 << fbx}"
    if h.FrameHeight > 1 << fby: return f"taller than {1 << fby}"
    return ""


def fit(a):
    path, fbx, fby, te, dav1d = a
    try:
        d = op.Decoder(recover=True); data = path.read_bytes()
        d.feed_ivf(data) if path.suffix == ".ivf" else d.feed_annexb(data)
    except Exception as e:                                               # noqa: BLE001  (the parser's own refusal is the answer)
        return path, 0, 0, "", f"not parsed: {type(e).__name__}"
    if d.errors: return path, len(d.frames), 0, "", "not parsed: " + str(d.errors[0][1])[:60]
    if not d.frames: return path, 0, 0, "", "no frame"
    big = max((d.tiles[t[0]][0] for t in d.frames), key=lambda h: h.UpscaledWidth * h.FrameHeight)
    size = f"{big.UpscaledWidth}x{big.FrameHeight}"
    for i, t in enumerate(d.frames):
        h = d.tiles[t[0]][0]; cols = len({d.tiles[k][0].MiColStart for k in t}); w = why(h, cols, fbx, fby, te)
        assert (w == "") == bool(HostDecoder.window_ok(h, cols, fbx=fbx, fby=fby, sb128=True, te=te, tpe=1)), f"{path}: frame {i}: {w or 'no reason'}"
        if w: return path, len(d.frames), i, size, w
    if dav1d:
        p = subprocess.Popen([dav1d, "-q", "-i", str(path), "-o", "-", "--muxer", "yuv", "--threads", "1", "--filmgrain", "0"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        got = 0
        while b := p.stdout.read(1 << 20): got += len(b)
        want = sum(frame_bytes(d.tiles[d.frames[k][0]][0]) for k in d.shown_frames())
        if p.wait() or not got or got != want: return path, len(d.frames), len(d.frames), size, f"no reference: dav1d rc={p.returncode}" + ("" if got == want else ", another size")
    return path, len(d.frames), len(d.frames), size, ""


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("what", nargs="+", type=Path); ap.add_argument("--fbx", type=int, default=12); ap.add_argument("--fby", type=int, default=12)
    ap.add_argument("--cols", type=int, default=8); ap.add_argument("--list", type=Path); ap.add_argument("--dav1d"); ap.add_argument("--jobs", type=int, default=1)
    a = ap.parse_args(argv)
    ps = [p for w in a.what for p in (sorted(q for q in w.rglob("*") if q.suffix in (".obu", ".ivf")) if w.is_dir() else [w])]
    assert ps, "no streams"
    n = collections.Counter(); good = []; frames = 0
    with multiprocessing.Pool(a.jobs) as pool:
        for p, total, ok, size, w in pool.imap(fit, [(p, a.fbx, a.fby, a.cols, a.dav1d) for p in ps]):
            print(f"{p.stem} {size or '-'} {total} frames: " + (w and f"{w} (frame {ok})" or "fits"), flush=True)
            n[w or "fits"] += 1
            if not w: good.append(p); frames += total
    for k, v in n.most_common(): print(f"# {v} {k}")
    print(f"# {len(good)} of {len(ps)} streams fit, {frames} coded frames")
    if a.list: a.list.write_text("".join(f"{p.resolve()}\n" for p in good))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
