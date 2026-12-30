"""The gate on the decoder's clock between two frames, at the register bus (K60-289, docs/chip-idle.md "Gate 1, the case list"). No stream.
Built with GATE_TWIN=1: a second dec_top on the clock that never stops is compared in every clock, so a write that comes too early for the
gate ends the run there.

beside: a register write whose address arrives at every clock around the one in which the gate shuts, and well behind it; address and data
together, the address up to three clocks ahead, the data ahead. For each: the clocks from the offer to the response are those of a write with the
gate open, and `shut` falls one clock behind the address. The writes: a header word, a filter header word, PERF_SEL, a CDF row out and
back, a soft reset, START of a frame.
refused: DEF_ADDR with a number that is no row (K60-303), both directions, while the gate is shut and right behind a row that is on its way: no
row goes out or is asked for, and the decoder is awake exactly as long as for a write to a plain register, then its clock stops again.
in_reset: aresetn for one clock, and the soft reset's register set without the bus, while the gate is shut.
The writers' ends (a picture row, sideband rows, a CDF save, with the gate shutting behind each) are test_dec_host_quit's and test_dec_host_early's."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

import dec_host_tb as TH
import host_regs as HR
from axil import AxiLite
from test_dec_host_quit import write_depth

HOLD = 64
WIDE = 1450                  # a CDF row of more than 4 symbols: it goes over the bus in four groups (rtl/cdf_map_pkg.sv, cdf_row_of)


async def fresh(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    ax = AxiLite(dut, dut.clk)
    for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_"):
        for n in ("arready", "rvalid"):
            getattr(dut, p + n).value = 0
    for p in ("m_axi_", "m_rf_axi_"):
        for n in ("awready", "wready", "bvalid"):
            getattr(dut, p + n).value = 0
    dut.aresetn.value = 0
    await ClockCycles(dut.clk, 4); await Timer(1, "ns")
    dut.aresetn.value = 1
    await write_depth(ax)
    return ax


@cocotb.test()
async def beside(dut):
    ax = await fresh(dut)
    s = lambda n: getattr(dut, "s_axi_" + n)
    hold = int(dut.u_gate.f_hold.value)
    now, rose, fell, at = [0], [], [], []                    # clocks: shut rises, shut falls, an address is in aw_v
    was = [0, 0]

    async def watch():
        while True:
            await RisingEdge(dut.clk); await ReadOnly()      # the values of the clock that begins here
            now[0] += 1
            sh, aw = int(dut.dec_shut.value), int(dut.aw_v.value)
            if sh != was[0]:
                (rose if sh else fell).append(now[0])
            if aw and not was[1]:
                at.append(now[0])
            was[:] = [sh, aw]
    cocotb.start_soon(watch())

    async def put(ch, clocks, **v):
        """One channel's offer, `clocks` from now."""
        if clocks:
            await ClockCycles(dut.clk, clocks); await Timer(1, "ns")
        for n, x in v.items():
            s(n).value = x
        s(ch + "valid").value = 1
        while True:
            await ReadOnly(); ok = int(s(ch + "ready").value)
            await RisingEdge(dut.clk); await Timer(1, "ns")
            if ok:
                break
        s(ch + "valid").value = 0

    async def write(a, d, lead=0):
        """lead: clocks the address comes ahead of the data (behind it if negative). Returns the clocks from the later offer to the response."""
        s("bready").value = 1
        one = cocotb.start_soon(put("aw", max(0, -lead), awaddr=a)); two = cocotb.start_soon(put("w", max(0, lead), wdata=d, wstrb=15))
        t0 = now[0] + abs(lead)
        while True:
            await ReadOnly()
            if int(s("bvalid").value):
                break
            await RisingEdge(dut.clk)
        n = now[0] - t0
        await one; await two
        await RisingEdge(dut.clk); await Timer(1, "ns")
        s("bready").value = 0
        return n

    async def over():
        for u in TH.decoders(dut):
            u.frame_busy.value = 0; u.seq_active.value = 0

    kinds = dict(header=(HR.R_HDR, None), filters=(HR.R_LH, None), perf_sel=(HR.R_PERF_SEL, None), row_out=(HR.R_DEF_ADDR, WIDE), row_back=(HR.R_DEF_ADDR, 1 << 31 | WIDE), no_row=(HR.R_DEF_ADDR, 1501),
                 reset=(HR.R_CTRL, HR.CTRL_RST), start=(HR.R_START, HR.START_FRAME))
    first = int(dut.hdr_w[0].value)
    stats = dict(writes=0, while_shut=0, at_the_end=0)
    normal = {}                                              # (kind, lead): the response time with the gate open
    for name, (addr, data) in kinds.items():
        for lead in (0, 1, 3, -2) if name in ("header", "start") else (0,):
            for off in [-20, *range(-5, 6), 40]:             # clocks from the gate's shutting to the address in aw_v
                # a write of nothing new, then the gate's clocks from there
                await ax.write(HR.R_HDR, first)
                await ReadOnly()
                while int(dut.awake.value):
                    await RisingEdge(dut.clk); await ReadOnly()
                await RisingEdge(dut.clk); await Timer(1, "ns")
                # `awake` was 0 for the first time in the clock before this one; shut comes hold clocks behind it, aw_v one behind the offer
                t = hold - 2 + off - max(0, -lead)
                if t < 0:
                    continue
                if t:
                    await ClockCycles(dut.clk, t); await Timer(1, "ns")
                n_r, n_f, n_a = len(rose), len(fell), len(at)
                d = data if data is not None else (first ^ 1 << 8 if name == "header" else 5 + stats["writes"] % 90)
                n = await write(addr, d, lead)
                a = at[n_a]
                stats["writes"] += 1
                if off < -5:
                    normal[name, lead] = n
                # reasons are 0 hold clocks before `shut` rises: the address in the clock before that keeps it open, in any later one finds it shut
                if len(fell) > n_f:
                    assert fell[n_f] == a + 1, f"{name} {off}: the gate opened {fell[n_f] - a} clocks behind the address"
                    stats["while_shut"] += 1; stats["at_the_end"] += rose[-1] == a
                elif off >= 1:
                    raise AssertionError(f"{name} {off}: the gate was not shut")
                if (name, lead) in normal:
                    assert n == normal[name, lead], f"{name} lead {lead}, {off}: answered after {n} clocks, {normal[name, lead]} with the gate open"
                await ClockCycles(dut.clk, 12); await Timer(1, "ns")
                if name == "header":
                    assert int(dut.hdr_w[0].value) == d, f"header {off}"
                    await ax.write(HR.R_HDR, first)
                if name == "perf_sel":
                    await ax.read(HR.R_PERF_VAL)
                if name == "reset":
                    await ax.write(HR.R_CTRL, 0)
                if name == "start":
                    assert int(dut.frame_busy.value), f"start {off}: no frame"
                    await over()
    dut._log.info(f"clocks from the offer to the response: {normal}; {len(rose)} times shut")
    assert hold < 3 or stats["at_the_end"] >= len(kinds), "no address came in the clock in which the gate shut"
    dut._log.info(f"OK: {dict(gate_beside=stats['writes'], **stats)}")


@cocotb.test()
async def refused(dut):
    ax = await fresh(dut)
    hold = int(dut.u_gate.f_hold.value); c = dict(awake=0, open=0, row=0, wakes=0); was = [1]

    async def watch():
        while True:
            await RisingEdge(dut.clk); await ReadOnly()
            sh = int(dut.dec_shut.value)
            c["awake"] += int(dut.awake.value) != 0; c["open"] += not sh; c["row"] += int(dut.hs_run.value); c["wakes"] += was[0] and not sh
            was[0] = sh

    async def asleep():
        for _ in range(4 * hold + 200):
            await RisingEdge(dut.clk); await Timer(1, "ns")
            if int(dut.dec_shut.value):
                return
        raise AssertionError(f"the decoder's clock does not stop again: awake {dut.awake.value}, hs_run {dut.hs_run.value}")

    async def cost(*writes):
        """the writes one behind the other into a sleeping decoder -> clocks with a reason to run, clocks its clock ran, clocks a row moved, times it woke"""
        await asleep(); await ClockCycles(dut.clk, 5); await Timer(1, "ns")
        for k in c:
            c[k] = 0
        for a, d in writes:
            await ax.write(a, d)
        await asleep(); await ClockCycles(dut.clk, 20); await Timer(1, "ns")
        return dict(c)
    cocotb.start_soon(watch())
    plain = await cost((HR.R_PERF_SEL, 5)); n = 0
    assert plain["wakes"] == 1 and plain["row"] == 0 and plain["open"] >= hold, plain
    for up in (0, 1 << 31):
        row = await cost((HR.R_DEF_ADDR, up | WIDE)); last = await cost((HR.R_DEF_ADDR, up | 1500))
        assert (row["row"], last["row"]) == (4, 1), f"a row that exists did not move: {row} {last}"
        two = await cost((HR.R_DEF_ADDR, up | WIDE), (HR.R_PERF_SEL, 6))
        for i in (1501, 1502, 1535, 1536, 1791, 2047, 2047 | 1 << 11, 1501 | 1 << 30):
            got = await cost((HR.R_DEF_ADDR, up | i))
            assert got == plain, f"DEF_ADDR {up | i:#x}: {got}, a plain register {plain}"
            got = await cost((HR.R_DEF_ADDR, up | WIDE), (HR.R_DEF_ADDR, up | i))
            assert got == two and got["row"] == row["row"], f"DEF_ADDR {up | i:#x} behind a row: {got}, a plain register there {two}"
            n += 2
    dut._log.info(f"a plain write: {plain}")
    dut._log.info(f"OK: {{gate_refused: {n}}}")


@cocotb.test()
async def in_reset(dut):
    """aresetn for one clock, and the soft reset's register set without the bus, while the gate is shut: the decoder must take both."""
    ax = await fresh(dut)
    n = 0
    for k in range(4):
        for u in TH.decoders(dut):
            u.frame_done_lvl.value = 1
        await ClockCycles(dut.clk, HOLD + 20); await Timer(1, "ns")
        assert int(dut.dec_shut.value), "not shut"
        if k & 1:
            HR.put_ctrl(dut, 1)
        else:
            dut.aresetn.value = 0
        await ClockCycles(dut.clk, 1); await Timer(2, "ns")
        if k & 1:
            HR.put_ctrl(dut, 0)
        dut.aresetn.value = 1                                # (dec_top's own registers have it for the clock that begins)
        await ClockCycles(dut.clk, 3)
        assert not int(dut.frame_done_lvl.value), f"{k}: the reset was not seen"
        n += 1
    dut._log.info(f"OK: {{gate_reset: {n}}}")
