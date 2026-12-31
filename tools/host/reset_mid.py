#!/usr/bin/env python3
"""A soft reset in the middle of a frame, on the card (BUG-103): stop frame 0 at a random moment, HostDecoder.reset(), decode frame 0 again from
the start and compare it with dav1d's. An image without p_valid's reset must fail now and then, one with it never.
    python reset_mid.py clip.ivf ref.yuv --card N --trials 300 --seed 1"""
import argparse, collections, random, sys, time
from pathlib import Path
import obu_parser as op
from decode import frame_bytes
from host_regs import HostDecoder, HostError
from hostlib import HostLib
from xdma import XdmaRegs, XdmaStage
a = argparse.ArgumentParser(); a.add_argument("clip"); a.add_argument("ref"); a.add_argument("--card", type=int, required=True)
a.add_argument("--trials", type=int, default=300); a.add_argument("--seed", type=int, default=1); a = a.parse_args()
d = op.Decoder(); d.feed_ivf(Path(a.clip).read_bytes())
assert not d.errors and d.shown_frames()[0] == 0, "frame 0 must be the first picture shown"
h0 = d.tiles[d.frames[0][0]][0]
want = open(a.ref, "rb").read(frame_bytes(h0))
regs = XdmaRegs(a.card); fast = HostLib(regs.path); host = HostDecoder(regs, poll_timeout=1.0, fast=fast); host.raw_planes = True; host.recover = False
st = XdmaStage(a.card); st.zero(); print("image:", host.identify(), "| frame 0:", h0.FrameWidth, "x", h0.FrameHeight, len(d.frames[0]), "tiles")
real = host.poll; arm = {"t": None, "hit": False, "span": 0.0}
class Stop(HostError): pass
def poll(addr, mask, value, what):
    if what.endswith("tile done"):
        if arm["t"] is not None:
            t, arm["t"] = arm["t"], None; t0 = time.perf_counter()
            while time.perf_counter() - t0 < t: pass
            arm["hit"] = not (host.rd(addr) & mask) == value       # still in the tiles when it was stopped
            raise Stop("stopped")
        t0 = time.perf_counter(); v = real(addr, mask, value, what); arm["span"] = time.perf_counter() - t0; return v
    return real(addr, mask, value, what)
host.poll = poll
def grown():
    """The counters that still count while it hangs: index -> how much more in the second pass (PERF_SEL 0x1E0, PERF_VAL 0x1E4)."""
    def one():
        r = []
        for i in range(128): host.wr(0x1E0, i); r.append(host.rd(0x1E4))
        return r
    x = one(); time.sleep(0.01); y = one()
    return {i: v - u for i, (u, v) in enumerate(zip(x, y)) if v != u}
def frame0():
    g = host.decode_frames_inter(d, (st.base, st.stage_len, st.read, st.write), name="reset_mid", pool=12, want_planes=True)
    try: fi, hdr, planes, t = next(g)
    finally: g.close()
    return b"".join(bytes(r) for p in range(hdr.NumPlanes) for r in planes[p])
def wrong(got):
    if got == want: return 0
    assert len(got) == len(want), (len(got), len(want))
    c = "B" if h0.BitDepth == 8 else "H"
    return sum(x != y for x, y in zip(memoryview(got).cast(c), memoryview(want).cast(c)))
host.reset(); w = wrong(frame0()); print("clean decode:", w, "samples wrong; tiles take %.1f ms" % (1e3 * arm["span"])); assert w == 0
span = arm["span"]; rnd = random.Random(a.seed); res = collections.Counter(); t_all = time.time()
for k in range(a.trials):
    t = rnd.uniform(0.02, 0.98) * span; arm["t"] = t
    try: frame0(); sys.exit("the frame was not stopped")
    except Stop: pass
    inside = arm["hit"]; host.reset()
    try: w = wrong(frame0()); kind = "right" if w == 0 else "WRONG"
    except HostError as e:
        w = "STATUS 0x%x ERR 0x%x growing %s" % (host.rd(0x010), host.rd(0x1E8), grown()); kind = "STUCK"; host.reset()
    res[kind, "inside the tiles" if inside else "after the tiles"] += 1
    if kind != "right":
        host.reset(); w2 = wrong(frame0()); print(f"trial {k}: stopped after {1e3*t:.3f} ms: {kind} {w}; the decode after that: {w2} samples wrong", flush=True)
print("RESET_MID", dict((" ".join(k), v) for k, v in res.items()), "in %.0f s" % (time.time() - t_all))
