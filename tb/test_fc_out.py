"""rtl/fc_out.sv (the chain's line segments into two frame-memory write ports) against a plain picture: bands of
random segments for three planes (two groups for luma, one or two for chroma, lines above the band's first line),
sent as the chain sends them (a plane stops within OUT_SLACK = 16 segments of its out_hold rising, here a random
number of them); every group must be written exactly once, to the right plane, place and with the right samples,
and the hold must keep every FIFO from overflowing. With segments of two planes waiting both ports are
in use, and no plane that has some waits longer than three clocks. With all three waiting, port 0 serves plane after plane, a clock each. The hold is compared with the segments sent and not yet written, `busy`
with the writes, and at the end each plane in turn is driven past its hold: err_ovf must be 0 until its FIFO is full, then 1.
Env: FO_SEED, FO_BANDS (default 30)."""
import os
import random
import cocotb
from px import PMASK, PW
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer


@cocotb.test()
async def fc_out_vs_picture(dut):
    rng = random.Random(int(os.environ.get("FO_SEED", "1")))
    bands = int(os.environ.get("FO_BANDS", "30"))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("y0", "in_valid", "in_line", "in_n4", "in_col", "in_y"):
        getattr(dut, s).value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    dut.rst.value = 0
    await RisingEdge(dut.clk); await Timer(1, "ns")
    cw = len(dut.in_col) // 3; fby = len(dut.y0) // 3; fbx = len(dut.wx) // 2
    expect = {}                                               # (plane, y, x4) -> 48-bit group, to be written once
    late = [0, 0, 0]; busy3 = [0, 0, 0]                       # clocks a plane with a backlog was not served; clocks it has had one
    stats = dict(two_backlogs=0, three_backlogs=0, segments=0, groups=0, both_ports=0, hold_clocks=0)
    written = [0]
    sent = [0, 0, 0]; left = [0, 0, 0]                        # segments sent, and groups of them written, in this band
    two = [2, 2, 2]; over = [None]                            # groups a segment; the plane that ignores its hold
    faw, hold_at = 6, 24                                      # the module's defaults

    async def monitor():
        n = 0; turn = None                                    # which plane is first moves on every clock from the reset on
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            n += 1
            if int(dut.rst.value):
                turn = None
            w = int(dut.we.value)
            if w:
                assert int(dut.busy.value) == 1, "a group on the ports and not busy"
                pl = int(dut.wplane.value); x = int(dut.wx.value); y = int(dut.wy.value); d = int(dut.wdata.value)
                for k in range(2):
                    if (w >> k) & 1:
                        key = ((pl >> (2 * k)) & 3, (y >> (fby * k)) & ((1 << fby) - 1), (x >> (fbx * k)) & ((1 << fbx) - 1))
                        assert key in expect, f"a group written that was not sent, or twice: plane {key[0]} line {key[1]} x {key[2]}"
                        got = (d >> (4 * PW * k)) & ((1 << 4 * PW) - 1)
                        assert got == expect[key], f"plane {key[0]} line {key[1]} x {key[2]}: written {got:012x}, sent {expect[key]:012x}"
                        del expect[key]; written[0] += 1; left[key[0]] += 1
                stats["both_ports"] += w == 3
            if over[0] is None:
                assert int(dut.err_ovf.value) == 0, "a segment was dropped at a FIFO"
            # behind the FIFO's memory stand its read and its output register, both full while there is a backlog
            served = {(int(dut.wplane.value) >> (2 * k)) & 3 for k in range(2) if (w >> k) & 1}
            for p in range(3):
                wait = sent[p] - left[p] // two[p] - 2
                late[p] = 0 if wait < 3 or p in served else late[p] + 1; busy3[p] = 0 if wait < 3 else busy3[p] + 1
                assert late[p] <= 3, f"plane {p} has a backlog and waits for the fourth clock"
                if wait >= 8 and over[0] is None:
                    assert (int(dut.out_hold.value) >> p) & 1 == ((1 << faw) - wait < hold_at), f"plane {p}: {wait} segments in the FIFO, hold {int(dut.out_hold.value):03b}"
            if all(b > 3 for b in busy3):
                t = ((int(dut.wplane.value) & 3) - n) % 3
                assert turn in (None, t), f"three planes wait, and port 0 serves plane {int(dut.wplane.value) & 3} out of its turn"
                turn = t; stats["three_backlogs"] += 1
            if sum(b > 3 for b in busy3) >= 2:
                stats["two_backlogs"] += 1
                assert w == 3, f"two planes have a backlog and the ports are used {w:02b}"
    cocotb.start_soon(monitor())
    for b in range(bands):
        ssx = rng.random() < 0.6
        y0 = [rng.randrange(40, (1 << fby) - 80) for _ in range(3)]
        dut.y0.value = sum(v << (fby * p) for p, v in enumerate(y0))
        todo = []
        for p in range(3):
            n4 = 2 if (p == 0 or not ssx) else 1
            segs = []
            two[p] = n4
            c0 = rng.choice([0, rng.randrange(0, (1 << (fbx - 2)) - 60) & ~1, (1 << (fbx - 2)) - 60])
            for c in range(c0, c0 + rng.choice([8, 24, 60]), n4):
                for yr in range(rng.randint(-19, -1), rng.randint(8, 70)):
                    segs.append((c, yr, n4, rng.getrandbits(4 * PW * n4)))
            todo.append(segs)
        sent[:] = [0, 0, 0]; left[:] = [0, 0, 0]
        idx = [0, 0, 0]; slack = [None, None, None]; rate = [rng.choice([1.0, 1.0, 0.5, 0.15]) for _ in range(3)]
        while any(idx[p] < len(todo[p]) for p in range(3)):
            await ReadOnly()
            hold = int(dut.out_hold.value)
            await Timer(1, "ns")
            v = 0; line = 0; n4s = 0; col = 0; yy = 0
            for p in range(3):
                if (hold >> p) & 1:
                    if slack[p] is None:
                        slack[p] = rng.randint(0, 16)         # the chain sends up to OUT_SLACK more
                    stats["hold_clocks"] += 1
                else:
                    slack[p] = None
                can = slack[p] is None or slack[p] > 0
                if idx[p] < len(todo[p]) and can and rng.random() < rate[p]:
                    c, yr, n4, d = todo[p][idx[p]]; idx[p] += 1
                    if slack[p] is not None:
                        slack[p] -= 1
                    v |= 1 << p; line |= d << (8 * PW * p); n4s |= n4 << (2 * p); col |= c << (cw * p); yy |= (yr & 0x1FF) << (9 * p)
                    for g in range(n4):
                        key = (p, y0[p] + yr, 4 * c + 4 * g)
                        assert key not in expect
                        expect[key] = (d >> (4 * PW * g)) & ((1 << 4 * PW) - 1)
                    stats["segments"] += 1; stats["groups"] += n4
            dut.in_valid.value = v; dut.in_line.value = line; dut.in_n4.value = n4s; dut.in_col.value = col; dut.in_y.value = yy
            await RisingEdge(dut.clk)
            for p in range(3):
                sent[p] += (v >> p) & 1
        await Timer(1, "ns")
        dut.in_valid.value = 0
        n = 0
        while expect:                                          # y0 may change only when the band's segments are all in: they are
            await RisingEdge(dut.clk); n += 1
            assert n < 20000, f"{len(expect)} groups never written"
        await Timer(1, "ns")
        assert int(dut.busy.value) == 0
    assert written[0] == stats["groups"] and stats["both_ports"] > 1000 and stats["two_backlogs"] > 1000 and stats["three_backlogs"] > 300 and stats["hold_clocks"] > 100, stats
    # each plane in turn goes on through its hold: every segment that finds room is written, the first that finds none is reported
    for q in range(3):
        over[0] = q
        dut.rst.value = 1; dut.in_valid.value = 0
        await ClockCycles(dut.clk, 2); await Timer(1, "ns")
        expect.clear(); sent[:] = [0, 0, 0]; left[:] = [0, 0, 0]; two[:] = [2, 2, 2]
        assert int(dut.busy.value) == int(dut.err_ovf.value) == int(dut.out_hold.value) == 0, "after a reset"
        dut.rst.value = 0; dut.in_n4.value = 0b101010; dut.y0.value = 0
        full = 0
        for i in range(500):
            await ReadOnly()
            hold = int(dut.out_hold.value)
            assert int(dut.err_ovf.value) == full, f"plane {q}, clock {i}: err_ovf {int(dut.err_ovf.value)}, a segment was {'' if full else 'not '}lost"
            await Timer(1, "ns")
            v = ((~hold & 7) | (1 << q)) if i < 300 else 0; line = col = yy = 0; took = [0, 0, 0]
            for p in range(3):
                if (v >> p) & 1:
                    n = sent[p]; d = rng.getrandbits(8 * PW)
                    line |= d << (8 * PW * p); col |= 2 * (n % 100) << (cw * p); yy |= n // 100 << (9 * p)
                    if sent[p] - left[p] // 2 - 2 == 1 << faw:
                        full = 1                              # no room: lost
                    else:
                        took[p] = 1
                        for g in range(2):
                            expect[(p, n // 100, 8 * (n % 100) + 4 * g)] = (d >> (4 * PW * g)) & ((1 << 4 * PW) - 1)
            dut.in_valid.value = v; dut.in_line.value = line; dut.in_col.value = col; dut.in_y.value = yy
            await RisingEdge(dut.clk)
            for p in range(3):
                sent[p] += took[p]
        assert full and not expect and int(dut.busy.value) == 0, f"plane {q}: {len(expect)} groups never written, overflow {full}"
    dut._log.info(f"OK: {stats}")
