#!/usr/bin/env python3
"""tile_past_end.py [--tiles N] [--jobs J] <stream>...: how far the arithmetic decoder reads past the end of a tile's bytes (K60-282,
docs/bitstream-reader.md). The specification (8.2.4, exit process for the symbol decoder) allows 14 bits of padding, SymbolMaxBits >= -14;
the decoder has no check of it. First line: the least SymbolMaxBits over all tiles of the streams as they are. Then the same tiles
damaged, at most N a stream (0: none), spread over it: the last k bytes cut off, half of them cut off, or eight bytes in the middle replaced at
random; how many of each end below -14 ("seen"). "same symbols": the damage changed nothing that is decoded, for instance cut padding.
"stopped": the syntax model gave up on the damaged tile (an exception)."""
import argparse
import collections
import copy
import multiprocessing
import random
import sys
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent)); sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tb"))
import mask_census as mc                                                 # noqa: E402
import obu_parser as op                                                  # noqa: E402
import tile_model as tm                                                  # noqa: E402

LIMIT = -14


class Symbols:
    """A hook of the symbol decoder: a running sum over the symbols of a tile."""
    def __init__(self):
        self.crc = 0

    def __call__(self, kind, n, value, *_):
        self.crc = zlib.crc32(f"{n},{value};".encode(), self.crc)


class Plain(tm.TileDecoder):
    def reconstruct_dequant(self, plane, x, y, txSz, eob):
        return []


def damaged(data, rng):
    n = len(data)
    for k in (1, 2, 3, 4, 8, 16):
        if n > k:
            yield f"{k} bytes cut", data[:n - k]
    if n > 1:
        yield "half cut", data[:n // 2]
    if n >= 32:
        yield "8 bytes changed", data[:n // 2] + rng.randbytes(8) + data[n // 2 + 8:]


def one(a):
    path, tiles = a
    rng, valid, res = random.Random(282), [], collections.Counter()
    every = max(1, len(op.parse_file(path).tiles) // tiles) if tiles else 0

    class Both(Plain):
        def __init__(self, hdr, data, hook=None, frame=None):
            self.whole = every and len(valid) % every == 0
            self.args = (copy.deepcopy(hdr), data, copy.deepcopy(frame)) if self.whole else None      # copies: the decode writes into both
            super().__init__(hdr, data, Symbols() if self.whole else None, frame=frame)

        def decode_tile(self):
            super().decode_tile(); valid.append(self.dec.max_bits)
            if not self.whole:
                return
            hdr, data, frame = self.args
            for what, d in damaged(data, rng):
                t = Plain(copy.deepcopy(hdr), d, Symbols(), frame=copy.deepcopy(frame)); stopped = ""
                try:
                    t.decode_tile()
                except Exception:                                        # any: the model is not written for damaged data
                    stopped = ", stopped"
                same = not stopped and t.dec.hook.crc == self.dec.hook.crc
                res[what, ("seen" if t.dec.max_bits < LIMIT else "not seen") + (", same symbols" if same else ", other symbols") + stopped] += 1

    for _ in mc.frames_of(path, Both):
        pass
    return Path(path).name, valid, res


def main():
    ap = argparse.ArgumentParser(); ap.add_argument("--tiles", type=int, default=4); ap.add_argument("--jobs", type=int, default=1); ap.add_argument("streams", nargs="+")
    a = ap.parse_args(); allv, total, failed = [], collections.Counter(), []
    with multiprocessing.Pool(a.jobs) as p:
        for name, valid, res in p.imap_unordered(one, [(s, a.tiles) for s in a.streams]):
            allv += valid; total += res
            print(f"{name}: {len(valid)} tiles, least SymbolMaxBits {min(valid)}", flush=True)
            if min(valid) < LIMIT:
                failed.append(name)
    print(f"as they are: {len(allv)} tiles, least {min(allv)}, below {LIMIT}: {sum(v < LIMIT for v in allv)} {failed}")
    for w in dict.fromkeys(k[0] for k in total):
        print(f"{w}: " + "; ".join(f"{k[1]}: {v}" for k, v in sorted(total.items()) if k[0] == w))
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
