"""The host that sleeps (docs/datasheet.md "Interrupt, idle, lock"): the streams of test_dec_host_inter with a host that reads a status register a second
time only after an interrupt. A cause that is lost, or one that is missing, leaves it asleep, and the run fails (IRQ_LIMIT clocks). IRQ_STATUS is cleared
before the register is read, as the datasheet tells a driver. The watchdog is on (IRQ_WD units) and must not fire. Then, on the same dec_host:
refused starts in a row, a tile without a frame among them (each must answer), a frame that stands still (the watchdog, twice), the idle pin after a soft reset, the lock on the reads, and
VERSION / FEAT against the build."""
import collections
import os
import cocotb
import cocotb.utils
from cocotb.triggers import ClockCycles, RisingEdge

import axil
import host_regs as HR
import test_dec_host_inter as M

POLLED = (HR.R_STATUS, HR.R_DMA_STATUS, HR.R_FS_STATUS)
NAMES = ("tile", "frame", "left", "load", "save", "err", "watchdog", "idle")
LIMIT = int(os.environ.get("IRQ_LIMIT", "2000000"))
WD = int(os.environ.get("IRQ_WD", "4"))
n = collections.Counter({f"by_{x}": 0 for x in NAMES} | dict(sleeps=0, started=0, refused=0, noframe=0, locked=0, clock_off=0))
rd, wr = axil.AxiLite.read, axil.AxiLite.write
last = [None]
HDR = range(HR.R_HDR, HR.R_HDR + 4 * HR.HDR_WORDS, 4)
words = {}                                                   # the header as the stream's host wrote it last


async def clear(ax, what=0xFF):
    """The write is answered before it has arrived: the read behind it waits for that, and then irq is down if nothing else stands."""
    await wr(ax, HR.R_IRQ_STATUS, what)
    await rd(ax, HR.R_IRQ_STATUS)


async def asleep(self, what):
    """until the pin is up; what stood is cleared and returned"""
    k = 0
    while not int(self.dut.irq.value):
        await RisingEdge(self.clk); k += 1
        n["clock_off"] += int(self.dut.dec_shut.value)
        assert k < LIMIT, f"no interrupt in {k} clocks, waiting for {what}: IRQ_STATUS 0x{await rd(self, HR.R_IRQ_STATUS):02x}, STATUS 0x{await rd(self, HR.R_STATUS):x}"
    st = await rd(self, HR.R_IRQ_STATUS)
    assert st, "irq is up and IRQ_STATUS is 0"
    await clear(self, st)
    n["sleeps"] += 1
    for i, x in enumerate(NAMES):
        n["by_" + x] += st >> i & 1
    return st


async def read(self, addr, expect=None):
    if addr in POLLED and last[0] == addr:                   # it asks again: from here on only when something has come
        st = await asleep(self, f"register 0x{addr:x}")
        assert not st & HR.IRQ_WATCHDOG, "the watchdog has fired in a good stream"
    last[0] = addr
    return await rd(self, addr, expect)


async def write(self, addr, data, strb=0xF):
    last[0] = None
    n["started"] += addr == HR.R_START and data & HR.START_FRAME != 0
    if addr in HDR:
        words[addr] = data
    await wr(self, addr, data, strb)


async def wake(ax, want, never=0, tries=50):
    """sleep until all of `want` have come"""
    got = 0
    for _ in range(tries):
        got |= await asleep(ax, f"causes 0x{want:x}, came 0x{got:x}")
        assert not got & never, f"causes 0x{got:x}, 0x{never:x} must not come"
        if got & want == want:
            return got
    raise AssertionError(f"causes 0x{got:x}, not 0x{want:x}")


async def header(ax, v):
    for i, a in enumerate(HDR):
        await wr(ax, a, v >> 32 * i & 0xFFFFFFFF)


@cocotb.test()
async def dec_host_irq(dut):
    env = lambda k, d: int(os.environ.get(k) or d)
    first = [True]

    async def armed(self, addr, data, strb=0xF):             # the mask and the watchdog before the host's first write
        if first[0]:
            first[0] = False
            assert not int(dut.irq.value) and await rd(self, HR.R_IRQ_MASK) == 0 and await rd(self, HR.R_WATCHDOG) == 0, "not off after the reset"
            await wr(self, HR.R_WATCHDOG, WD); await wr(self, HR.R_IRQ_MASK, 0x7F)     # (idle would wake it in place of a cause that is lost)
        await write(self, addr, data, strb)
    axil.AxiLite.read, axil.AxiLite.write = read, armed
    try:
        await M.decode_streams(dut)
    finally:
        axil.AxiLite.read, axil.AxiLite.write = rd, wr
    ax = axil.AxiLite(dut, dut.clk)
    await wr(ax, HR.R_IRQ_MASK, 0xFF)
    # one of each a frame. (That a frame has left wakes nobody here: its CDF save ends later, and the host sleeps on that)
    st = await rd(ax, HR.R_IRQ_STATUS)
    came = {x: n["by_" + x] + (st >> NAMES.index(x) & 1) for x in ("frame", "left")}
    assert set(came.values()) == {n["started"]}, f"{n['started']} frames started, causes that came: {came}"
    # refused: a sample depth of 12 in the header as it stands. The same causes come each time, though ERR and STATUS already stand
    at = HR.pack(HR.HDR_FIELDS, {f[0]: 15 if f[0] == "bit_depth" else 0 for f in HR.HDR_FIELDS})
    whole = sum(words[a] << 32 * i for i, a in enumerate(HDR))
    await header(ax, whole & ~at | 12 * (at & -at))
    for k in range(3):
        await clear(ax)
        await wr(ax, HR.R_START, HR.START_FRAME)
        await wake(ax, HR.IRQ_FRAME | HR.IRQ_ERR, HR.IRQ_LEFT | HR.IRQ_WATCHDOG)
        await wr(ax, HR.R_START, HR.START_TILE)
        await wake(ax, HR.IRQ_TILE | HR.IRQ_ERR, HR.IRQ_LEFT | HR.IRQ_WATCHDOG)
        n["refused"] += 1
    # a frame without its tiles stands still: the watchdog says so, again after the same time; it does nothing else
    await header(ax, whole)
    await wr(ax, HR.R_WATCHDOG, 1); await clear(ax)
    await wr(ax, HR.R_START, HR.START_FRAME)
    t = []
    for k in range(2):
        await wake(ax, HR.IRQ_WATCHDOG); t.append(cocotb.utils.get_sim_time("ns"))
    clocks = (t[1] - t[0]) / M.CLK_NS
    assert 65536 - 200 < clocks < 65536 + 200, f"the watchdog's second time is {clocks} clocks after the first"
    assert await rd(ax, HR.R_STATUS) & 1 << 3 and not int(dut.idle.value), "the frame is gone"
    await wr(ax, HR.R_WATCHDOG, 0); await clear(ax)
    await HR.soft_reset(ax)
    assert await rd(ax, HR.R_IRQ_MASK) == 0xFF, "a soft reset has cleared the mask"
    await wake(ax, HR.IRQ_IDLE, HR.IRQ_WATCHDOG)
    # asleep while the decoder's clock stands still: a soft reset stops the decoder at once, and `idle` still waits for the reads the memory owes. Nothing
    # else can come then: every other cause needs a reason for the clock to run (dec_host's awake), or a write, which starts it
    mem = M.BUS["mem"]; mem.slow = lambda a: 3000
    await wr(ax, HR.R_LD_CFG, 2); await wr(ax, HR.R_START, HR.START_LOAD)      # the CDF rows, from where the last frame's came
    for k in range(2000):
        if int(dut.rd_live.value) & 1 and mem.in_flight:
            break
        await RisingEdge(dut.clk)
    else:
        raise AssertionError("the load has asked for nothing")
    await HR.soft_reset(ax); await clear(ax)
    assert not int(dut.idle.value), "idle, and the memory owes the load's reads"
    off = n["clock_off"]
    await wake(ax, HR.IRQ_IDLE, 0xFF & ~HR.IRQ_IDLE)
    assert n["clock_off"] - off > 1000, f"asleep behind the reset, and the decoder's clock stood still for {n['clock_off'] - off} clocks of it"
    mem.slow = None
    # refused: a tile while no frame runs, with a good header (K60-298). It has no frame to end, and answers each time
    for k in range(3):
        await clear(ax)
        await wr(ax, HR.R_START, HR.START_TILE)
        await wake(ax, HR.IRQ_TILE | HR.IRQ_ERR, HR.IRQ_FRAME | HR.IRQ_LEFT | HR.IRQ_WATCHDOG)
        assert await rd(ax, HR.R_ERR) & 4, "a tile without a frame, and ERR bit 2 is down"
        n["noframe"] += 1
    await clear(ax)
    # the lock
    row = 5 | 1 << 31
    await wr(ax, HR.R_PERF_SEL, 0)
    pin = env("TS_DBG_READ", 1)                             # 0: the integrator's pin closes the reads, without the lock
    for lock in (False, True):
        closed = lock or not pin
        if lock:
            await wr(ax, HR.R_READ_LOCK, 1); await wr(ax, HR.R_READ_LOCK, 0); await HR.soft_reset(ax)
        for k in range(8): await wr(ax, HR.R_DEF + 4 * k, 0xA5000000 | k)
        await rd(ax, HR.R_ID)                                # (the last write has arrived)
        kept = [int(dut.def_w[k].value) for k in range(8)]
        await wr(ax, HR.R_DEF_ADDR, row); await rd(ax, HR.R_ID)
        got = [await rd(ax, HR.R_DEF + 4 * k) for k in range(8)]
        counts = [await rd(ax, r) for r in (HR.R_PERF_SYN, HR.R_PERF_REC, HR.R_PERF_VAL)]
        assert await rd(ax, HR.R_READ_LOCK) == (1 if lock else 2 * pin)
        if closed:
            assert not any(got) and not any(counts), f"locked, and read {got}, {counts}"
            assert [int(dut.def_w[k].value) for k in range(8)] == kept, "locked, and a CDF row was read into DEF_DATA"
            n["locked"] += 1
        else:
            assert got != kept and any(got), "the row was not read back"
    # what it is
    v = {r: await rd(ax, r) for r in (HR.R_CFG, HR.R_VERSION, HR.R_FEAT_SIZE, HR.R_FEAT)}
    c = v[HR.R_CFG]
    geom = dict(fbx=c >> 16 & 0x7F, fby=c >> 8 & 0xFF, te=c >> 24 & 0xF, tpe=(c >> 28 & 7) + 1, pk10=bool(c & HR.CFG_PK10), sb128=bool(c >> 1 & 1))
    f = HR.features(v[HR.R_VERSION], v[HR.R_FEAT_SIZE], v[HR.R_FEAT], geom)
    assert (geom["te"], geom["tpe"], geom["fbx"], geom["fby"]) == (env("TE", 1), env("TPE", 1), env("FBX", 9), env("FBY", 9)) and f["cache_kb"] == env("REF_CACHE", 0), (geom, f)
    assert f["depths"] == [8, 10] and f["formats"] == ["4:2:0", "mono"] and not f["film_grain"], f
    await ClockCycles(dut.clk, 20)
    assert int(dut.idle.value), "nothing runs and idle is down"
    dut._log.info(f"features: {f}")
    dut._log.info(f"OK: {dict(n)}")
