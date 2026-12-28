"""The CDF rows over 64 wires (rtl/cdf_gather.sv, cdf_pick.sv, cdf_save.sv; K60-264) against a table: the defaults sent in groups
with gaps, some rows given up in the middle; an engine's copy of them, write-backs into either tile's; then saves: every
beat of the CDF area in order, whoever is slow; and saves given up at any clock, with a beat that stands still until it is
taken and a whole save right behind. CW_ROUNDS, CW_SEED."""
import bisect
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

import cdf_map as M

DEPTH = 8


@cocotb.test()
async def over_64_wires(dut):
    rng = random.Random(int(os.environ.get("CW_SEED", "1")))
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("def_we", "def_addr", "def_grp", "def_data", "init", "two", "tile", "wb_we", "wb_addr", "wb_data", "start", "stop", "take"):
        getattr(dut, s).value = 0
    n = dict(rows=0, given_up=0, saves=0, beats=0, waits=0, stops=0, held=0, clocks=0)
    asks = [(M.RTL_ROW[i], g) for i in range(M.ROWS) for g, _ in M.row_groups(i, 0)]

    async def edge():
        await RisingEdge(dut.clk); await Timer(1, "ns")

    async def reset():
        dut.rst.value = 1; dut.start.value = 1               # (a start during a reset is none)
        await edge(); await edge()
        dut.rst.value = 0; dut.start.value = 0

    def word(i):
        """A row with nothing where it has no room."""
        e = 48 if M.RTL_ROW[i] < 1024 else 16 if M.RTL_ROW[i] < 1536 else 240
        return rng.getrandbits(6) << 240 | rng.choice([rng.getrandbits(e), rng.getrandbits(e), (1 << e) - 1])

    async def send(defs, gaps):
        order = list(range(M.ROWS))
        if gaps:
            rng.shuffle(order)
        for i in order:
            gs = M.row_groups(i, v := word(i))
            if gaps and len(gs) > 1 and rng.random() < 0.1:      # given up: the row keeps what it had
                gs, v = gs[:rng.randint(1, 3)], None
            for g, d in gs:
                dut.def_we.value, dut.def_addr.value, dut.def_grp.value, dut.def_data.value = 1, M.RTL_ROW[i], g, d
                await edge()
                while gaps and rng.random() < 0.2:
                    dut.def_we.value = 0; dut.def_data.value = rng.getrandbits(64)
                    await edge()
            if v is None:
                dut.def_we.value = 0; n["given_up"] += 1
                await reset()
            else:
                defs[i] = v; n["rows"] += 1
        dut.def_we.value = 0

    async def save(t, rows, p_take, stop_at=None):
        """The save of tile t's rows, taken with probability p_take a clock (None: in spells); stop_at: given up in that clock."""
        want = [r >> (64 * k) & (1 << 64) - 1 for r in rows for k in range(4)]
        dut.tile.value = t; dut.start.value = 1; dut.take.value = 0
        await edge()
        dut.start.value = 0
        k = asked = clocks = 0; held = None; spell, p = 0, p_take
        while k < len(want):
            if p_take is None:
                if not spell:
                    spell, p = rng.randint(5, 80), rng.choice((0, 0.1, 0.5, 1))
                spell -= 1
            take = rng.random() < p
            stop = stop_at is not None and clocks >= stop_at
            dut.take.value = take; dut.stop.value = stop
            await ReadOnly()
            v, b = int(dut.beat_v.value), int(dut.beat.value)
            if int(dut.rb_en.value):
                assert asked < len(asks) and (int(dut.rb_addr.value), int(dut.rb_grp.value)) == asks[asked], f"request {asked}: row {int(dut.rb_addr.value)} group {int(dut.rb_grp.value)}"
                asked += 1
                done = bisect.bisect_right(ends, k)              # groups handed out with k beats
                assert asked - done <= DEPTH, f"{asked - done} groups on their way"
            if held is not None:
                assert (v or stop) and b == held, f"beat {k} changed while it waited: {b:x}, was {held:x}"
                n["held"] += 1
            if v:
                assert b == want[k], f"beat {k} (row {k // 4}, {k % 4}): {b:x}, the table says {want[k]:x}"
            if stop:
                # from here on: what is shown stands until it is taken, no request goes out after this clock's
                shown = b
                for j in range(rng.randint(0, 12)):
                    await edge()
                    dut.take.value = 0
                    await ReadOnly()
                    if j or not take:
                        assert int(dut.beat.value) == shown, "the beat changed after the stop"
                    else:
                        shown = int(dut.beat.value)
                    assert not int(dut.rb_en.value), "a request after the stop"
                await edge()
                dut.take.value = 0; dut.stop.value = 0; n["stops"] += 1
                return None
            n["waits"] += not v
            held = b if v and not take else None
            if v and take:
                k += 1; n["beats"] += 1
            clocks += 1
            assert clocks < 400000, "the save does not end"
            await edge()
        dut.take.value = 1
        for _ in range(12):
            await ReadOnly()
            assert not int(dut.beat_v.value) and not int(dut.rb_en.value), "more after the last beat"
            await edge()
        dut.take.value = 0
        assert asked == len(asks)
        n["saves"] += 1
        return clocks

    # the beat count at which each group is handed out whole
    ends, at = [], 0
    for i in range(M.ROWS):
        wide = M.RTL_ROW[i] >= 1536
        ends += [at + j + 1 for j in range(4)] if wide else [at + 4]
        at += 4
    await reset()
    dut.take.value = 1
    for _ in range(12):                                      # a reset starts no save
        await ReadOnly()
        assert not int(dut.beat_v.value) and not int(dut.rb_en.value), "a save without a start"
        await edge()
    dut.take.value = 0
    defs = [0] * M.ROWS
    await send(defs, False)
    for r in range(int(os.environ.get("CW_ROUNDS", "3"))):
        if r:
            await send(defs, True)
        dut.init.value = 1; dut.two.value = 1
        await edge()
        dut.init.value = 0; dut.two.value = 0
        while int(dut.busy.value):
            await edge()
        rows = [list(defs), list(defs)]
        for _ in range(2500):
            t, i = rng.randint(0, 1), rng.randrange(M.ROWS)
            dut.tile.value = t; dut.wb_we.value = 1; dut.wb_addr.value = M.RTL_ROW[i]
            rows[t][i] = word(i); dut.wb_data.value = rows[t][i]
            await edge()
        dut.wb_we.value = 0
        n["clocks"] = await save(r & 1, rows[r & 1], 1)
        assert n["clocks"] <= 4 * M.ROWS + 8, f"{n['clocks']} clocks for {4 * M.ROWS} beats taken at once"
        for j in range(60):
            t = rng.randint(0, 1)
            await save(t, rows[t], rng.choice((1, 0.5, None)), stop_at=j if j < 24 else rng.randrange(6200))
            if j % 12 == 11:
                await save(t, rows[t], rng.choice((None, 0.6)))
    assert n["given_up"] >= 5 * (int(os.environ.get("CW_ROUNDS", "3")) - 1), n
    dut._log.info(f"OK: {n}")
