#!/usr/bin/env python3
"""lr_census.py <stream.ivf> [frames]: the loop restoration units of a stream's first frames, from the syntax model (K60-257): one map
a plane and frame, a letter a unit: . none, W Wiener, S self-guided. Shows whether a clip gives the restoration filter any work."""
import sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op


class Dec(tm.TileDecoder):
    def reconstruct_dequant(self, plane, x, y, txSz, eob): return None


def main():
    d = op.parse_file(sys.argv[1]); last = int(sys.argv[2]) if len(sys.argv) > 2 else 1; seq = sm.SequenceState(); it = iter(d.frame_headers)
    for fi, tl in enumerate(d.frames[:last]):
        h = next(it)
        while h.show_existing_frame: seq.show_existing(h); h = next(it)
        t0 = time.monotonic(); ctx = seq.start_frame(h); lr = {}; summ = []
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]; dec = Dec(th, data, None, frame=ctx); dec.decode_tile(); lr.update(dec.LrType); summ.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        seq.end_frame(h, summ, frame_cdfs=ctx.cdfs)
        print(f"frame {fi} {h.UpscaledWidth}x{h.FrameHeight} (coded width {h.FrameWidth}) {'intra' if h.FrameIsIntra else 'inter'} superblocks of {128 if h.use_128x128_superblock else 64}, "
              f"{len(tl)} tiles, cdef {'on' if h.enable_cdef else 'off'}, units {list(h.LoopRestorationSize)}, {time.monotonic() - t0:.0f} s", flush=True)
        ch = {tm.RESTORE_NONE: ".", tm.RESTORE_WIENER: "W", tm.RESTORE_SGRPROJ: "S"}
        for p in range(h.NumPlanes):
            q = {(r, c): v for (pl, r, c), v in lr.items() if pl == p}
            if not q: print("  plane", p, "no restoration"); continue
            R, C = max(r for r, _ in q) + 1, max(c for _, c in q) + 1; s = ["".join(ch[q[r, c]] for c in range(C)) for r in range(R)]; j = "".join(s)
            print(f"  plane {p}: {R}x{C} units, W {j.count('W')} S {j.count('S')} none {j.count('.')}:", " ".join(s))


main()
