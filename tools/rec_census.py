#!/usr/bin/env python3
"""rec_census.py stream.ivf first last (K60-291): the kinds of block records a frame has, and the extension words of 120 bits each needs beside its main word
(docs/block-record.md), from the syntax model alone. Per frame: records, share of each kind, words a record, and for a
store of 1,024 main and 1,024 extension words the fewest records that fill it anywhere in a tile (1,024: the extension never sets the depth)."""
import sys, time
from collections import Counter
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tb"))
import tile_model as tm, seq_model as sm, obu_parser as op
W = 120
def kind(b):
    """kind, extension words: OBMC a word for above k and left k together; the others cut into words from the lowest bit"""
    if b["inter"] and not b["intrabc"]:
        if b["obmc"]: return "obmc", max(1, len(b["obmc"]["above"]), len(b["obmc"]["left"]))
        if b["ls"]: return "warp", 2
        if b["cmv"] and not b["cmv"]["intra"]: return "chroma4", -(-76 * len(b["cmv"]["units"]) // W)
        return "inter", 0
    if b["intrabc"]: return "copy", 0
    if b["pal"][0] or b["pal"][1]: return "palette", 2 if b["pal"][1] else 1
    return "intra", 0
if __name__ == "__main__":
    path, lo, hi = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]); d = op.parse_file(path); seq = sm.SequenceState(); it = iter(d.frame_headers)
    for fi, tl in enumerate(d.frames):
        h = None
        for h in it:
            if h.show_existing_frame: seq.show_existing(h); continue
            break
        if h is None or fi > hi: break
        ctx = seq.start_frame(h); t0 = time.monotonic(); sums = []; K = Counter(); w = 0; n = 0; least = 1024
        for k, ti in enumerate(tl):
            th, data = d.tiles[ti]; dec = tm.TileDecoder(th, data, None, frame=ctx); dec.decode_tile()
            sums.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
            if fi < lo: continue
            ws = []
            for b in dec.blocks:
                q, x = kind(b); K[q] += 1; K[q + " words"] += x; K[x] += 1; ws.append(x)
            n += len(ws); w += sum(ws); a = s = 0
            for e in range(len(ws)):                      # the longest stretch that fits: words <= 1024 and records <= 1024
                s += ws[e]
                while s > 1024: s -= ws[a]; a += 1; least = min(least, e - a + 1)
        seq.end_frame(h, sums, frame_cdfs=ctx.cdfs)
        if fi >= lo and n: print(f"frame {fi} records {n} words/record {w / n:.3f} fewest records in a full store {least} | with 0 .. 4 words " + " / ".join(str(K[i]) for i in range(5)) + " | " + " ".join(f"{q} {100 * K[q] / n:.1f}% ({K[q + ' words'] / K[q]:.2f})" for q in ("intra", "palette", "copy", "inter", "obmc", "warp", "chroma4") if K[q]), round(time.monotonic() - t0), "s", flush=True)
