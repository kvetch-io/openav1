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
import features as ft                                                   # noqa: E402
import mask_census as mc                                                 # noqa: E402
import obu_parser as op                                                  # noqa: E402
import tile_model as tm                                                  # noqa: E402


class Census(tm.TileDecoder):
    """The tile decoder without the dequantised values: they are not needed here."""
    def reconstruct_dequant(self, plane, x, y, txSz, eob):
        return []


def features(path):
    """({row: count}, {row: set of values}) of a stream."""
    n = collections.Counter(); s = collections.defaultdict(set)
    n["frames shown again (show_existing_frame)"] = sum(1 for h in op.parse_file(path).frame_headers if h.show_existing_frame)
    for _, _, decs in mc.frames_of(path, Census):
        ft.count(n, s, decs[0].h, decs)
    return n, s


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
