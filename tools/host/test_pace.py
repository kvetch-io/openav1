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
import decode              # noqa: E402
import pace                # noqa: E402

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
                    self.perf_note(f"{name} frame {fi} tile row {r}", 10, 0.0)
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
        old, orows, opath = run(False, Path(t))
        assert len(orows) == 2 and not any(k.startswith("P_") for k in orows[0]) and "no pace counters" in old, old
        assert {k: v for k, v in rows[0].items() if not k.startswith("P_")} == orows[0]      # nothing else moved
        try: pace.read(str(opath)); raise AssertionError("pace.py took a file without the counters")
        except SystemExit as e: assert "no pace counters" in str(e)
    print("OK: {host_pace: decode.py with and without the pace counters}")


if __name__ == "__main__":
    main()
