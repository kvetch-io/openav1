"""fit.py <stream> [last]: of the warped blocks of a stream (local: fitted matrix; global: the frame's), luma: which share of the samples lies in strips
of up to 64x64 whose reference region fits the 72 x 72 patch, and which share of horizontal neighbours (8x8 pairs) read the same reference rows"""
import sys, os, types, collections
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../tb"))
import tile_model as tm, seq_model as sm, obu_parser as op, recon_model as rm
ST = {}
class D(tm.TileDecoder):
    def find_warp_samples(self):
        super().find_warp_samples(); ST[(self.MiRow, self.MiCol)] = (self.NumSamples, [list(c) for c in self.CandList])
d = op.parse_file(sys.argv[1]); seq = sm.SequenceState(); it = iter(d.frame_headers); last = int(sys.argv[2]) if len(sys.argv) > 2 else 1 << 30
W4, H4 = tm.T.Num_4x4_Blocks_Wide, tm.T.Num_4x4_Blocks_High; T = collections.Counter(); mx = [0, 0]; PF = collections.Counter()
def account(k, p, x, y, w, h):
    for sy in range(y, y + h, 64):
        for sx in range(x, x + w, 64):
            ww, hh = min(64, x + w - sx), min(64, y + h - sy)
            f = lambda cx, cy: ((p[2] * cx + p[3] * cy + p[0]) >> 16, (p[4] * cx + p[5] * cy + p[1]) >> 16)
            c = [[f(sx + i + 4, sy + j + 4) for i in range(0, ww, 8)] for j in range(0, hh, 8)]
            xs = [q[0] for r in c for q in r]; ys = [q[1] for r in c for q in r]; nx, ny = max(xs) - min(xs) + 15, max(ys) - min(ys) + 15
            mx[0] = max(mx[0], nx); mx[1] = max(mx[1], ny); T[k] += ww * hh
            if nx <= 72 and ny <= 72: T[k + " fits"] += ww * hh
            if max(ww, hh) == 64: ok = p[2] - 65536 + abs(p[3]) <= 1170 and p[5] - 65536 + abs(p[4]) <= 1170; T[k + (" 64 by the rule" if ok else " 64 sent to 32")] += ww * hh; PF[fi, k, ok] += ww * hh   # rtl/warp_strip.sv
            for r in c:
                for i in range(0, len(r) - 1, 2):
                    T[k + " pairs"] += 1; T[k + " same rows"] += r[i][1] == r[i + 1][1]
for fi, tl in enumerate(d.frames):
    if fi > last: break
    for h in it:
        if h.show_existing_frame: seq.show_existing(h); continue
        break
    ctx = seq.start_frame(h); S = []; ST.clear()
    for k, ti in enumerate(tl):
        th, data = d.tiles[ti]; dec = D(th, data, None, frame=ctx); dec.decode_tile(); S.append(sm.TileSummary(dec, keep_cdf=(k == h.context_update_tile_id)))
        for b in dec.blocks:
            if not b.get("inter") or b.get("intrabc"): continue
            w, hh = W4[b["size"]] * 4, H4[b["size"]] * 4
            if b["motion_mode"] == tm.LOCALWARP:
                n, cl = ST[(b["r"], b["c"])]
                o = types.SimpleNamespace(MiSize=b["size"], MiRow=b["r"], MiCol=b["c"], Mv=[list(b["mvs"][0])], NumSamples=n, CandList=cl)
                o.resolve_divisor = rm.FrameRecon.resolve_divisor; o.setup_shear = lambda wp: rm.FrameRecon.setup_shear(o, wp); o.warp_from_sums = lambda *x: rm.FrameRecon.warp_from_sums(o, *x)
                rm.FrameRecon.warp_estimation(o)
                if o.LocalValid and rm.FrameRecon.setup_shear(o, o.LocalWarpParams)[0]: account("local", o.LocalWarpParams, b["c"] * 4, b["r"] * 4, w, hh)
            elif b["ymode"] in (tm.GLOBALMV, tm.GLOBAL_GLOBALMV) and not h.force_integer_mv and min(w, hh) >= 8:
                for r in b["ref"]:
                    if r > 0 and h.GmType[r] > 1 and rm.FrameRecon.setup_shear(types.SimpleNamespace(resolve_divisor=rm.FrameRecon.resolve_divisor), h.gm_params[r])[0]: account("global", h.gm_params[r], b["c"] * 4, b["r"] * 4, w, hh)
    seq.end_frame(h, S, frame_cdfs=ctx.cdfs)
print(os.path.basename(sys.argv[1]), dict(T), "largest region", mx)
print("by frame", {str(k): v for k, v in sorted(PF.items())})
