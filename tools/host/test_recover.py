#!/usr/bin/env python3
"""HostDecoder.decode_frames_inter with recover (tb/host_regs.py, AV1-21) against a register file that says "done" to
everything except where a test wants a fault: a frame that hangs, a write error, an error bit. The frame is lost, those that
refer to it are lost by name, the next key frame is decoded, and a dead decoder ends the run. No simulator, no pictures:
python3 tools/host/test_recover.py"""
import random
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tb")]
import host_regs as HR      # noqa: E402
import obu_parser as op     # noqa: E402
from test_parser import ivf, units     # noqa: E402


class Regs:
    """fault(frame, register, value) -> the value read; frame counts the START_FRAME writes from 0."""
    def __init__(self, fault=lambda f, a, v: v):
        self.fault, self.frame, self.frozen, self.log = fault, -1, False, []
        self.tiles, self.mem = [], {}

    def wr(self, a, v):
        self.log.append((a, v))
        if a == HR.R_START and v & HR.START_TILE: self.tile(dict(self.log[-40:]))
        if a == HR.R_START and v & HR.START_FRAME: self.frame += 1

    def tile(self, reg):
        """Lane 0's tile lies in the piece of memory written for it, which starts where no frame buffer or default area is."""
        a, n = reg[HR.R_TILE_RD + 4] << 32 | reg[HR.R_TILE_RD], reg[HR.R_TILE_RD + 8]
        assert any(b <= a and a + n <= b + len(m) for b, m in self.mem.items()) and n, (hex(a), n)
        self.tiles.append(next(bytes(m[a - b:a - b + n]) for b, m in reversed(self.mem.items()) if b <= a and a + n <= b + len(m)))

    def rd(self, a):
        v = {HR.R_STATUS: HR.ST_TILE_DONE | HR.ST_FRAME_DONE, HR.R_FS_STATUS: HR.FS_LD_DONE | HR.FS_SV_DONE,
             HR.R_ID: HR.ID_VALUE, HR.R_CFG: 0x810A0A21}.get(a, 0)
        return self.fault(self.frame, a, v)


def play(data, fault=lambda f, a, v: v, recover=True):
    d = op.Decoder(recover=True); d.feed_ivf(data)
    r = Regs(fault)
    h = HR.HostDecoder(r, poll_timeout=0.05); h.identify(); h.recover = recover
    r.log.clear()
    size = 1 << 28
    r.mem = {}                                           # the pieces written, by address: every tile the registers name must be in the last one
    out = [(fi, t.get("error")) for fi, _, _, t in h.decode_frames_inter(d, (0, size, None, r.mem.__setitem__), pool=12, want_planes=False)]
    assert [fi for fi, _ in out] == list(range(len(d.frames)))
    return [e for _, e in out], r


def main():
    clip = units((ROOT / "streams/inter/mf_small_8bit.ivf").read_bytes())
    n = len(clip)
    data = ivf(clip + clip)
    good, r0 = play(data)
    assert good == [None] * 2 * n and play(data, recover=False)[1].log == r0.log
    d = op.Decoder(); d.feed_ivf(data)
    assert r0.tiles == [d.tiles[idx[0]][1] for idx in d.frames], "the bytes at a tile's address are not the tile's"
    hang = {"tile done": (HR.R_STATUS, HR.ST_TILE_DONE, 0), "frame done": (HR.R_STATUS, HR.ST_FRAME_DONE, 0),
            "CDF save": (HR.R_FS_STATUS, HR.FS_SV_DONE, 0), "write error": (HR.R_DMA_STATUS, HR.DMA_ERR, HR.DMA_ERR),
            "Golomb length": (HR.R_ERR, 1, 1), "vector the specification forbids; a reference read failed": (HR.R_ERR, 0x12, 0x12)}
    for k in range(n):
        for what, (reg, mask, val) in hang.items():
            out, _ = play(data, lambda f, a, v: v & ~mask | val if f == k and a == reg else v)
            assert what in out[k] and out[:k] == [None] * k and out[n:] == [None] * n, (k, what, out)
            assert all(e is None or "holds no picture" in e for e in out[k + 1:n]), out
            if k == 0:
                assert all(out[1:n]), out                # everything refers to the key frame
    try:
        play(data, lambda f, a, v: v | HR.DMA_FLUSH_BUSY if f == 1 and a == HR.R_DMA_STATUS else v)
    except HR.HostError as e:
        assert "reset" in str(e), e
    else:
        raise AssertionError("a writer that never ends was taken for a lost frame")
    deep = units((ROOT / "streams/synth2/c420_12bit.ivf").read_bytes()); m = len(deep)   # 12 bits in the middle of a stream (K60-247)
    out, r = play(ivf(clip + deep + clip))
    assert out[:n] == out[n + m:] == [None] * n and all("12-bit video is not supported" in e or "holds no picture" in e for e in out[n:n + m]), out
    assert "12-bit" in out[n] and r.frame == 2 * n - 1, "a 12-bit frame reached the decoder"
    flips = lost = gave_up = 0
    for k in range(400):                                 # damaged headers the parser lets through, and behind every second one a frame that the decoder
        # gives up (ERR bit 0) before the damaged unit: both in one stream. Until 2027-01-01 the register file said "done" to all 400, and no frame was lost
        rng = random.Random(k)
        t = [bytearray(x) for x in clip]
        u = rng.randrange(n); t[u][rng.randrange(min(60, len(t[u])))] ^= 1 << rng.randrange(8)
        f0 = rng.randrange(u) if u and k & 1 else None
        out, _ = play(ivf([bytes(x) for x in t] + clip), lambda f, a, v: v | 1 if f == f0 and a == HR.R_ERR else v)
        assert out[-n:] == [None] * n, (k, out)
        assert f0 is None or "Golomb length" in out[f0] and out[:f0] == [None] * f0, (k, f0, out)
        flips += 1; gave_up += f0 is not None; lost += sum(e is not None for e in out)
    print(f"OK: {dict(faults=n * len(hang), flips=flips, gave_up=gave_up, lost=lost, refused_12bit=m)}")


if __name__ == "__main__":
    main()
