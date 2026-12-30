#!/usr/bin/env python3
"""The pace counters on the host's side (tb/host_regs.py pace_sels, pace_frame, read_recon_hist; tools/host/pace.py; decode.py
--perf-tiles --perf-recon; K60-230): decode.py's own main() over a register file in Python, as an image with the counters and
as one without them, where PERF_SEL 96 + i shows the count at 64 + i. No simulator, no card: python3 tools/host/test_pace.py"""
import contextlib
import csv
import io
import subprocess
import sys
import tempfile
import types
from pathlib import Path
HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "tb"), str(HERE)]
import host_regs as HR     # noqa: E402
import obu_parser          # noqa: E402
import decode              # noqa: E402
import pace                # noqa: E402

TWO_ROWS = HERE.parents[1] / "streams" / "synth2" / "big_sb128_tiles_8bit.ivf"      # two by two tiles, superblocks of 128
STREAM = HERE.parents[1] / "streams" / "inter" / "inter2a_8bit.ivf"
# a frame of two tile rows on four engines: own clocks and lateness after each row (cumulative), late_r after each
ROWS = [dict(own=(700, 900, 100, 0), late=(5, 60, 0, 0), ext=(0, 0, 0, 0), late_r=50, tile=1200),
        dict(own=(1500, 1000, 300, 0), late=(50, 50, 55, 50), ext=(0, 7, 0, 0), late_r=55, tile=2300)]


class Regs:
    """PERF_SEL / PERF_VAL as rtl/dec_top.sv and pace_cnt.sv answer; every other register reads 0."""
    path = "stub"

    def __init__(self, has):
        self.has, self.sel, self.row, self.writes = has, 0, None, []

    def wr(self, a, v):
        self.writes.append((a, v))
        if a == HR.R_PERF_SEL: self.sel = v & 0x7F

    def rd(self, a):
        if a != HR.R_PERF_VAL or self.row is None: return 0
        i = self.sel
        if i >= 96 and self.has:
            i -= 96
            return (HR.PACE_ID << 16 | 4 if i == 0 else self.row["late_r"] if i == 1 else self.row["own"][i - 8] if 8 <= i < 12
                    else self.row["late"][i - 16] if 16 <= i < 20
                    else self.row["ext"][i - 24] if 24 <= i < 28 else 0)
        if i >= 96: i -= 32                                  # an older image: recon_top answers for [6] = 1
        if i >= 64: return 1000 + i
        return self.row["tile"] if i == 59 else self.row["tile"] + 100 if i in (0, 32) else 300 if i == 30 else 0


def run(has, tmp):
    regs = Regs(has)
    sys.modules["hostlib"] = types.SimpleNamespace(HostLib=lambda path: None)
    sys.modules["xdma"] = types.SimpleNamespace(XdmaRegs=lambda n: regs, XdmaStage=lambda n: types.SimpleNamespace(
        zero=lambda: None, stage_len=1, base=0, read=None, write=None))

    class Host(HR.HostDecoder):
        def identify(self): return dict(fbx=10, fby=10, lanes=2, uram=1, sb128=0, pk10=0)

        def decode_frames_inter(self, d, mem, name, pool, want_planes):
            for fi in range(2):
                for r, row in enumerate(ROWS):
                    regs.row = row
                    self.perf_note(f"{name} frame {fi} tile row {r}", 10, 0.0, last=r == len(ROWS) - 1)
                yield fi, d.tiles[d.frames[fi][0]][0], None, {}
    decode.HostDecoder = Host
    p, r = tmp / f"perf{has}.csv", tmp / f"recon{has}.csv"
    sys.argv = ["decode.py", str(STREAM), "--perf-tiles", str(p), "--perf-recon", str(r)]
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        try: decode.main()
        except SystemExit as e: assert not e.code, e.code
    assert {a for a, _ in regs.writes} == {HR.R_PERF_SEL}
    return out.getvalue(), list(csv.DictReader(open(r))), r


def whole_picture(log, rec, rows):
    """A frame's C_ columns (PictureClocks), and that its counters are read when flush and frame state are through, not before."""
    assert rec["C_start_to_end"] == sum(32 + i for i, n in enumerate(HR.RECON_BST) if n != "B_IDLE"), rec      # this register file's B_IDLE stands still
    assert rec["C_sum"] == rec["C_load"] + rec["C_picture"] and rec["C_picture"] == rec["C_start_to_end"] - rec["C_host_gaps"] and rec["C_frozen"] == 1, rec
    last = max(i for i, x in enumerate(log) if x == ("w", HR.R_START, HR.START_TILE))
    busy = max(i for i, x in enumerate(log) if x[:2] == ("r", HR.R_DMA_STATUS))
    hist = min(i for i, x in enumerate(log) if i > last and x == ("w", HR.R_PERF_SEL, 59))
    assert last < busy and hist > min(i for i, x in enumerate(log) if i > last and x[:2] == ("r", HR.R_DMA_STATUS)), "the histogram was read before the picture's end"


def rows_of_a_clip():
    """decode_frames_inter on frames of several tile rows with the counters on. Between a row's end and the next START_TILE the
    filter chain catches up, so the pause must be short (K60-294): the host reads the engines' own clocks and PERF_SYN / PERF_REC
    there, no other counter, and has the next row's registers ready."""
    import test_recover as TR
    log, frames = [], [0]

    class Card(TR.Regs):
        sel = 0

        def tile(self, reg): pass

        def wr(self, a, v):
            super().wr(a, v); log.append(("w", a, v))
            if a == HR.R_PERF_SEL: self.sel = v

        def rd(self, a):
            log.append(("r", a, self.sel))
            if a == HR.R_CFG: return 0x840A0A23                  # four engines, sb128
            return (HR.PACE_ID << 16 | 4 if self.sel == 96 else self.sel) if a == HR.R_PERF_VAL else super().rd(a)

    class Host(HR.HostDecoder):
        def tile_row_seq(self, *a, **k):
            log.append(("pack",)); return super().tile_row_seq(*a, **k)
    d = obu_parser.Decoder()
    d.feed_ivf(TWO_ROWS.read_bytes())
    h = Host(Card(), poll_timeout=0.05); h.identify(); h.perf_tiles, h.perf_recon = [], True
    pauses = most = 0
    for fi, _, _, _ in h.decode_frames_inter(d, (0, 1 << 28, None, lambda a, b: None), pool=12, want_planes=False):
        own = {32, 96, 104, 105, 106, 107}              # (32: B_IDLE, PictureClocks)
        starts = [i for i, x in enumerate(log) if x == ("w", HR.R_START, HR.START_TILE)]
        for a, b in zip(starts, starts[1:]):
            part = log[a:b]
            sels = {x[2] for x in part if x[:2] == ("w", HR.R_PERF_SEL)}
            n = sum(x[1] in (HR.R_PERF_SEL, HR.R_PERF_VAL, HR.R_PERF_SYN, HR.R_PERF_REC) for x in part if x[0] != "pack")
            assert sels <= own and {104, 105, 106, 107} <= sels, f"counters read between two tile rows of frame {fi}: {sorted(sels)}"
            assert ("pack",) not in part, f"frame {fi}: a tile row's registers worked out between two rows"
            pauses += 1; most = max(most, n)
        assert {x[2] for x in log[starts[-1]:] if x[:2] == ("w", HR.R_PERF_SEL)} >= {59, 97, 104}, "the frame's last reading is not whole"
        recs = h.perf_tiles[-len(starts):]
        assert [r["gap_s"] is None for r in recs] == [True] + [False] * (len(starts) - 1), recs
        assert "T_tile_busy" in recs[-1]["recon"] and HR.pace_frame([r["recon"] for r in recs])["P_engines"] == 107
        whole_picture(log, recs[-1]["recon"], len(starts))
        frames[0] += 1; log.clear()
    h = Host(Card(), poll_timeout=0.05); h.identify(); h.perf_tiles = []                 # a run for the frame rate: --perf-tiles at most
    log.clear()
    assert len(list(h.decode_frames_inter(d, (0, 1 << 28, None, lambda a, b: None), pool=12, want_planes=False))) == frames[0]
    assert h.clocks is None and not [x for x in log if x[1:2] in ((HR.R_PERF_SEL,), (HR.R_PERF_VAL,))], "a run without --perf-recon reads the counters"
    assert pauses >= 2 and most <= 28, (pauses, most)
    return frames[0], pauses, most


def main():
    if not (HERE / "libhostregs.so").exists():               # decode.py asks for the file; nothing here calls it
        subprocess.run(["bash", str(HERE / "build_hostlib.sh")], check=True, stdout=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory() as t:
        new, rows, path = run(True, Path(t))
        assert len(rows) == 2
        # row 0: engine 1 with 900; row 1: engine 0 with 800 more
        want = dict(P_engines=1700, P_late=55, P_own0=1500, P_own1=1000, P_own2=300, P_own3=0, P_late0=50, P_late1=50, P_late2=55, P_late3=50, P_ext0=0, P_ext1=7, P_ext2=0, P_ext3=0)
        assert {k: int(v) for k, v in rows[0].items() if k.startswith("P_")} == want, rows[0]
        f = pace.read(str(path))[0]
        assert (f["tile"], f["late"], f["clean"], f["engines"], f["behind"], f["paced"]) == (2300, 55, 2245, 1700, 545, False), f
        assert "late bytes 110 (2.39 %" in new and "at most 1,090" in new, new
        assert pace.pictures(pace.read(str(path))) is None                                  # no whole pictures in that file
        r = [dict(rows[0], C_load="8000", C_picture=str(p), C_tail=str(p - 2300), C_sum=str(8000 + p), C_slack="9") for p in (102300, 5602300)]
        g = [pace.split(str(i), x) for i, x in enumerate(r)]
        assert [x["whole"] for x in g] == [110245, 5610245] and "1 over 5.5 M" in pace.pictures(g) and "most 5,610,245 in 1," in pace.pictures(g), pace.pictures(g)
        old, orows, opath = run(False, Path(t))
        assert len(orows) == 2 and not any(k.startswith("P_") for k in orows[0]) and "no pace counters" in old, old
        assert {k: v for k, v in rows[0].items() if not k.startswith("P_")} == orows[0]      # nothing else moved
        try: pace.read(str(opath)); raise AssertionError("pace.py took a file without the counters")
        except SystemExit as e: assert "no pace counters" in str(e)
    f, p, m = rows_of_a_clip()
    print(f"OK: {{host_pace: decode.py with and without the pace counters; {p} pauses between tile rows in {f} frames, at most {m} counter accesses in one}}")


if __name__ == "__main__":
    main()
