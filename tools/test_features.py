#!/usr/bin/env python3
"""tb/features.py against another decoder's count: chroma modes are counted for blocks that carry chroma, and for no others.
The model's record of a luma-only block says DC, so until K60-299 "intra UV DC" was too high. EXPECT is what dav1d with the hooks of
tools/toolcov counts on the same streams (tools/tool_coverage.py); all rows of both are compared by its `selftest`, which needs that build."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "tools"), str(ROOT / "tb")]
import stream_features as sf                                             # noqa: E402

EXPECT = {"synth2/odd_8bit": 8, "synth/synth_8bit": 11, "inter/inter_10bit": 13, "synth2/mono_8bit": 0}

if __name__ == "__main__":
    bad = blocks = 0
    for name, want in EXPECT.items():
        n = sf.features(str(ROOT / "streams" / f"{name}.ivf"))[0]
        uv, y = (sum(v for k, v in n.items() if k.startswith(p)) for p in ("intra UV ", "intra Y "))
        assert uv <= y == n["blocks: intra"], f"{name}: {uv} chroma modes, {y} luma modes, {n['blocks: intra']} intra blocks"
        blocks += y
        if n["intra UV DC"] != want:
            bad += 1; print(f"{name}: intra UV DC {n['intra UV DC']}, dav1d {want}")
    print(f"{'%Error' if bad else 'OK'}: {{'features': {len(EXPECT)}, 'intra_blocks': {blocks}, 'different': {bad}}}")
    sys.exit(bool(bad))
