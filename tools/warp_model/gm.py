"""gm.py <ivf> <out.json> [last]: per decoded frame the global-motion type and parameters of each reference, the reference slots' picture order (mc_census.py's frame loop)"""
import sys, json, os
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../tb"))
import tile_model as tm, seq_model as sm, obu_parser as op
d = op.parse_file(sys.argv[1]); seq = sm.SequenceState(); it = iter(d.frame_headers); last = int(sys.argv[3]) if len(sys.argv) > 3 else 1 << 30
out = {}
for fi, tl in enumerate(d.frames):
    if fi > last: break
    for h in it:
        if h.show_existing_frame: seq.show_existing(h); continue
        break
    ctx = seq.start_frame(h); S = []
    for k, ti in enumerate(tl):
        th, data = d.tiles[ti]; dec = tm.TileDecoder(th, data, None, frame=ctx); dec.decode_tile()
        S.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
    seq.end_frame(h, S, frame_cdfs=ctx.cdfs)
    gp = getattr(h, "gm_params", None)
    out[fi] = dict(type=[int(x) for x in h.GmType], params=None if gp is None else [[int(v) for v in r] for r in gp])
    json.dump(out, open(sys.argv[2], "w"))
    print(fi, out[fi], flush=True)
