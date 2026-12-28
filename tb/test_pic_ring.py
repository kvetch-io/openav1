"""rtl/pic_ring.sv, the final picture's ring of single-port memories (K60-265), against a plain picture. The bench plays the chain and the
flush by the three rules the ring rests on: segments of all three planes go anywhere into the rows from `released` up to `flushed` + WIN - 1,
reads anywhere into the rows from `flushed` up to `released` - 1, both nearly every clock; rows are released (after `busy` has fallen) and
flushed at random. Every read is compared two clocks later, a clock without one must show noise. Then:
  reset     segments and reads of the clocks around a reset are dropped, what was written before is still there
  clash     a slot read and written in one clock (rule broken on purpose, +ring_clash_go): the read must come back wrong. Without that
            plusarg the same clock must end the simulation (RING_FATAL=1, the suite pic_ring_fatal)
Env: PR_N clocks (default 30000), PR_SEED, FBX, FBY, FRAME_WIN2, SB128 (tb/runner.py), PR_SB128 the stream's superblock size
(2: another one in every picture, as a new sequence header may bring it; SB128=1 builds)."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer
from px import PW

FBX = int(os.environ.get("FBX", "9")); FBY = int(os.environ.get("FBY", "10"))
WIN = int(os.environ.get("FRAME_WIN2", "3")); SIZES = int(os.environ.get("PR_SB128", os.environ.get("SB128", "0")))
G = 4 * PW


@cocotb.test()
async def pic_ring_vs_picture(dut):
    rng = random.Random(int(os.environ.get("PR_SEED", "1")))
    big = SIZES != 0; cw = FBX - 2; rows = (1 << FBY) >> (7 if big else 6); win = WIN or rows
    lines = lambda p: (128 if big else 64) >> (p > 0)
    rtl = hasattr(dut, "n_rd")                               # the netlist of a fault run has no noise and no clash check
    pic = {}                                                  # (plane, line, group) -> (samples, the clock it was sent in)
    known = [[[] for _ in range(rows)] for _ in range(3)]     # pairs of groups whose two groups are written, by plane and row
    st = dict(reads=0, writes=0, both=0, same_plane=0, neighbours=0, idle=0, frames=0, frames_64=0, clash=0, wraps=0)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("y0", "in_valid", "in_line", "in_n4", "in_col", "in_y", "rd_re", "rd_plane", "rd_x", "rd_y"):
        getattr(dut, s).value = 0
    dut.sb128.value = big; dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    await Timer(1, "ns"); dut.rst.value = 0

    def write(segs):
        """[(plane, line, first group, samples of 1 or 2 groups)], a plane at most once"""
        v = line = n4 = col = y = y0 = 0
        for p, l, g, d in segs:
            rel = rng.randint(max(-256, l - (1 << FBY) + 1), min(255, l)); base = l - rel
            n = 1 if p else 2
            v |= 1 << p; line |= d << (8 * PW * p); n4 |= n << (2 * p); col |= g << (cw * p); y |= (rel & 0x1FF) << (9 * p); y0 |= base << (FBY * p)
        dut.in_valid.value = v; dut.in_line.value = line; dut.in_n4.value = n4; dut.in_col.value = col; dut.in_y.value = y; dut.y0.value = y0

    def seg(p, row):
        l = row * lines(p) + rng.choice([0, lines(p) - 1, rng.randrange(lines(p)), rng.randrange(lines(p))])
        g = rng.randrange(1 << (FBX - 3)) if p else 2 * rng.randrange(1 << (FBX - 3))
        return (p, l, g, rng.getrandbits(G if p else 2 * G))

    def note(s):
        p, l, g, d = s
        for i in range(1 if p else 2):
            pic[p, l, g + i] = d >> (G * i) & ((1 << G) - 1)
        if (p, l, g & ~1) in pic and (p, l, g | 1) in pic:
            known[p][l // lines(p)].append((l, g >> 1))

    def read(r):
        dut.rd_re.value = r is not None
        p, l, x = r if r else (rng.randrange(3), rng.randrange(1 << FBY), rng.randrange(1 << (FBX - 3)))
        dut.rd_plane.value = p; dut.rd_y.value = l; dut.rd_x.value = 8 * x

    want = lambda r: pic[r[0], r[1], 2 * r[2]] | pic[r[0], r[1], 2 * r[2] + 1] << G
    before = None                                             # the read of the clock before: its words show after this clock's edge
    flushed = released = 0; stop = False; last_idle = None
    for t in range(int(os.environ.get("PR_N", "30000"))):
        # ---- the sequencer
        if stop and not int(dut.busy.value) and t > stop:
            released += 1; stop = False
        elif released < rows and not stop and rng.random() < 0.012:
            stop = t + 1                                      # the row's last segment has been sent
        if flushed < released and rng.random() < 0.01:
            flushed += 1; st["wraps"] += flushed > win
        if flushed == rows:
            flushed = released = 0; pic.clear(); st["frames"] += 1; st["frames_64"] += not big
            if SIZES == 2:
                big = not big; dut.sb128.value = big; rows = (1 << FBY) >> (7 if big else 6); win = WIN or rows
            known = [[[] for _ in range(rows)] for _ in range(3)]
        # ---- the chain
        segs = []
        first = released + (1 if stop else 0)                 # after its last segment a row gets no more
        if first < min(rows, flushed + win):
            segs = [seg(p, rng.randrange(first, min(rows, flushed + win))) for p in range(3) if rng.random() < 0.8]
        # ---- the flush
        r = None
        if flushed < released and rng.random() < 0.9:
            p = rng.randrange(3); q = rng.randrange(flushed, released)
            if known[p][q]:
                r = (p, *rng.choice(known[p][q]))
        write(segs); read(r)
        exp = want(r) if r else None
        for s in segs:
            note(s)
        st["reads"] += r is not None; st["writes"] += len(segs); st["both"] += bool(r and segs)
        st["same_plane"] += bool(r and any(s[0] == r[0] for s in segs))
        st["neighbours"] += bool(r and any(s[0] == r[0] and s[1] // lines(s[0]) - r[1] // lines(r[0]) == win - 1 for s in segs))
        await RisingEdge(dut.clk); await ReadOnly()
        got = int(dut.rd_data.value)
        assert int(dut.busy.value) == bool(segs), f"clock {t}: busy is wrong: the sequencer would release a row with a segment on its way, or wait"
        if before:
            assert got == before[1], f"clock {t}: plane {before[0][0]} line {before[0][1]} x {8 * before[0][2]}: read {got:020x}, written {before[1]:020x}"
        else:
            assert not rtl or got != last_idle, f"clock {t}: a clock without a read holds its data"
            last_idle = got; st["idle"] += 1
        before = (r, exp) if r else None
        await Timer(1, "ns")
    write([]); read(None)
    for _ in range(4):
        await RisingEdge(dut.clk)
    await Timer(1, "ns")

    # ---- a reset: what is sent or asked for with it is dropped, the memories keep the rest
    a, b = (0, 5, 2, rng.getrandbits(2 * G)), (0, 5, 2, rng.getrandbits(2 * G))
    write([a]); await RisingEdge(dut.clk); await Timer(1, "ns")
    write([]); await RisingEdge(dut.clk); await RisingEdge(dut.clk); await Timer(1, "ns")
    dut.rst.value = 1; write([b]); read((0, 5, 1)); await RisingEdge(dut.clk); await Timer(1, "ns")
    write([b]); await RisingEdge(dut.clk); await Timer(1, "ns")
    assert not int(dut.busy.value), "busy in a reset"
    dut.rst.value = 0; write([]); read(None)
    for _ in range(3):
        await RisingEdge(dut.clk)
    await Timer(1, "ns")
    read((0, 5, 1)); await RisingEdge(dut.clk); await Timer(1, "ns")
    read(None); await RisingEdge(dut.clk); await ReadOnly()
    assert int(dut.rd_data.value) == a[3], "a segment sent during a reset was written, or an older one lost"
    await Timer(1, "ns")

    # ---- the rule broken: the segment is at its slot one clock after it was sent; then the read comes
    fatal = os.environ.get("RING_FATAL") == "1"
    for i in range(0 if not rtl else 1 if fatal else 60):
        p = i % 3; q = rng.randrange(rows); s0 = seg(p, q); s0 = (p, s0[1], s0[2] & ~1, s0[3])
        for s in ([s0] if p == 0 else [s0, (p, s0[1], s0[2] | 1, rng.getrandbits(G))]):
            write([s]); note(s); await RisingEdge(dut.clk); await Timer(1, "ns")
        write([])
        for _ in range(3):
            await RisingEdge(dut.clk)
        await Timer(1, "ns")
        write([seg(p, q)]); await RisingEdge(dut.clk); await Timer(1, "ns")
        write([]); read((p, s0[1], s0[2] >> 1))
        if fatal:
            dut._log.info("RING_FATAL: the clash comes now")
        await RisingEdge(dut.clk); await Timer(1, "ns")
        read(None); await RisingEdge(dut.clk); await ReadOnly()
        assert not fatal, "NO STOP: a clash went through"
        assert int(dut.rd_data.value) != want((p, s0[1], s0[2] >> 1)), f"plane {p}: a read that met a write in its slot came back right"
        st["clash"] += 1; await Timer(1, "ns")
        for _ in range(3):
            await RisingEdge(dut.clk)
        await Timer(1, "ns")
    dut._log.info(f"OK: {st}")
