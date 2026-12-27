"""rtl/cdf_store.sv with rtl/cdf_rows.sv against a table (AV1-28): the filling with the defaults, one copy or two (how many
clocks, which rows, a reset in the middle), then reads and write-backs as the symbol loop makes them: a read beside the
write-back of its row, a read one clock before it (wb_pre), reads that follow at once, the word held until the next read,
the other tile's copy untouched. At the end of each round every row is read. TPE=1 or 2 (environment), CS_ROUNDS."""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

ROWS = [*range(765), *(0x400 + i for i in range(466)), *(0x600 + i for i in range(270))]     # cdf_map_pkg: 3 and 4 symbols, 2, up to 16
COUNT = 63 << 240


def room(row):
    """The bits a row keeps: its entries (3, 1 or 15) and the counter."""
    return COUNT | ((1 << 48) - 1 if row < 0x400 else 0xFFFF if row < 0x600 else (1 << 240) - 1)


@cocotb.test()
async def against_a_table(dut):
    rng = random.Random(int(os.environ.get("CS_SEED", "1"))); tpe = int(dut.TPE.value)
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    for s in ("init", "two", "tile", "rd_en", "rd_addr", "wb_we", "wb_addr", "wb_data", "wb_pre", "wb_pre_addr", "def_row", "def_q"):
        getattr(dut, s).value = 0
    mem = [{}, {}]                                          # the table: row -> word, of each copy
    n = dict(reads=0, beside=0, ahead=0, held=0, tiles=0)
    word = lambda: rng.choice([rng.getrandbits(246), rng.getrandbits(246), rng.getrandbits(246), (1 << 246) - 1, 0])

    async def edge():
        await RisingEdge(dut.clk); await Timer(1, "ns")

    async def reset():
        dut.rst.value = 1
        await edge()
        await ReadOnly()
        assert not int(dut.busy.value) and not int(dut.def_rq.value), "busy after a reset"
        await edge()
        dut.rst.value = 0

    async def fill(two, stop=None):
        """A tile's start; `stop`: a reset after so many clocks."""
        order = [rng.sample(ROWS, len(ROWS)) for _ in range(2 if two and tpe > 1 else 1)]
        rows = [(k, r) for k, o in enumerate(order) for r in o]
        dut.init.value, dut.two.value = 1, two
        await ReadOnly()
        assert int(dut.busy.value) and not int(dut.def_rq.value), "not busy in the clock of init"
        await edge()
        dut.init.value = 0; dut.two.value = rng.getrandbits(1)
        for i, (k, r) in enumerate(rows):
            if i == stop:
                return await reset()
            dut.def_row.value = r; q = word()
            await ReadOnly()
            assert int(dut.busy.value) and int(dut.def_rq.value), f"row {i} of {len(rows)} not asked for"
            await edge()
            dut.def_q.value = q; mem[k][r] = q & room(r)
        dut.def_row.value = rng.choice(ROWS)
        await ReadOnly()
        assert int(dut.busy.value) and not int(dut.def_rq.value), "the last row's write: busy, nothing asked for"
        await edge()
        dut.def_q.value = word()
        await ReadOnly()
        assert not int(dut.busy.value), "busy after the last row"
        await edge()

    def check(want, what):
        hit = int(dut.rd_hit.value); part = int((dut.rd_alt if hit else dut.rd_raw).value)
        assert int(dut.rd_data.value) == want, f"{what}: read {int(dut.rd_data.value):x}, the table says {want:x}"
        assert part == want, f"{what}: rd_hit {hit}, that part is {part:x}, the table says {want:x}"

    async def work(clocks):
        near = [rng.choice(ROWS)] * 3; pre = None; want = None; t = int(dut.tile.value); idle = 0
        for _ in range(clocks):
            pick = lambda: rng.choice(near) if rng.random() < 0.6 else rng.choice(ROWS)
            if tpe > 1 and pre is None and idle and rng.random() < 0.1:
                t ^= 1; dut.tile.value = t; n["tiles"] += 1
                can = False                                 # nothing goes on in the clock of a change
            else:
                can = True
            # the write-back announced a clock ago, or one out of the blue
            we = pre is not None or (can and rng.random() < 0.2); wa = pre if pre is not None else pick()
            wd = word() & room(wa); dut.wb_we.value, dut.wb_addr.value, dut.wb_data.value = we, wa, wd if we else rng.getrandbits(246)
            re = can and rng.random() < 0.5; ra = pick(); dut.rd_en.value, dut.rd_addr.value = re, ra
            now = can and rng.random() < 0.3; pa = pick(); dut.wb_pre.value, dut.wb_pre_addr.value = now, pa
            await ReadOnly()
            assert not int(dut.busy.value) and not int(dut.def_rq.value), "busy without init"
            if want == "next":                              # read a clock ahead of its write-back: the word is the one on wb_data now
                check(wd, f"row {wa:x} read a clock before its write-back"); want = None
            elif want is not None:
                check(want[1], f"row {want[0]:x}"); n["held"] += 1
            if we:
                mem[t][wa] = wd
            if re:
                want = "next" if now and pa == ra else (ra, mem[t][ra])
                n["reads"] += 1; n["ahead"] += want == "next"; n["beside"] += we and wa == ra
                near = [near[1], near[2], ra]
            pre = pa if now else None; idle = not (we or re or now)
            await edge()
        for s in ("rd_en", "wb_pre"):
            getattr(dut, s).value = 0
        dut.wb_we.value = pre is not None
        if pre is not None:
            wd = word() & room(pre); dut.wb_addr.value, dut.wb_data.value = pre, wd; mem[t][pre] = wd
        await edge()
        dut.wb_we.value = 0
        await edge()

    async def all_rows():
        for t in range(tpe):
            dut.tile.value = t
            await edge()
            before = None
            for r in rng.sample(ROWS, len(ROWS)) + [None]:
                dut.rd_en.value = r is not None; dut.rd_addr.value = r or 0
                await ReadOnly()
                if before is not None:
                    check(mem[t][before], f"copy {t}, row {before:x} at the end")
                await edge()
                before = r

    await reset()
    await fill(1, stop=700)
    for i in range(int(os.environ.get("CS_ROUNDS", "3"))):
        if i == 2:
            await fill(1, stop=len(ROWS) + 5)               # a reset while the second copy fills
        await fill(int(i != 1))                             # the second round's fill leaves the second copy as it is
        await work(4000)
        await all_rows()
    assert all(v > 100 for k, v in n.items() if k != "tiles" or tpe > 1), n
    dut._log.info(f"OK: {n}")
