"""How long the soft reset lasts when a host gives it as docs/datasheet.md says (Reset): CTRL bit 0 written, n reads of a decoder register, each waited
for, bit 0 cleared. The host cannot count decoder clocks; this bench does, for the fastest masters the register port allows. No stream.

ordered: the write is answered before the first read goes out; every offer comes in the first clock it can, every answer is taken at once.
beside: the first read is offered in the same clock as the write (a bus that puts no order between the two); the rest as above.
crossed: ordered, from a master on a clock of its own (250 MHz, the card's PCIe side), every handshake through two registers of the other clock.

For each and n = 1 .. HR.RST_READS + 2: the clocks in which the decoder's `rst` is up. HR.RST_READS reads give at least HR.RST_CLOCKS on all three, and one
more read never fewer than HR.RST_READ_CLOCKS more. One read alone does not reach RST_CLOCKS on any of them: a meter that calls everything long enough ends here.
dec_top's own reset registers (`rst_e`, one for each tile engine and one for the rest, K60-304) are up in the very same clocks.

hard: aresetn low for RST_CLOCKS, the decoder awake and asleep: rst_e is up for as many clocks, one later, and the decoder's clock gives an edge in each.
An address of the reference fetch is on offer when aresetn falls: it is off the bus after the first edge, though dec_top is cleared only by the second (rtl/axi_rd_guard.sv;
seen without the reference caches, whose own registers stand between)."""
import cocotb
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge, Timer

import dec_host_tb as TH
import host_regs as HR
from test_dec_host_gate import HOLD, fresh

FAST = 4                                                     # ns: the other clock
A_AR = 4                                                     # ref_fetch ast_t: an address on offer


@cocotb.test()
async def length(dut):
    ax = await fresh(dut)
    s = lambda n: getattr(dut, "s_axi_" + n)
    s("bready").value = 1; s("rready").value = 1; s("wstrb").value = 0xF
    up = [0]; every = (1 << len(dut.rst_e)) - 1

    async def meter():
        while True:
            await RisingEdge(dut.clk); await ReadOnly()      # the clock that begins here
            up[0] += int(dut.rst.value)
            assert int(dut.rst_e.value) == (every if int(dut.rst.value) else 0), f"dec_top's resets {int(dut.rst_e.value):b}, dec_host's {int(dut.rst.value)}"
    cocotb.start_soon(meter())

    async def edge():
        await RisingEdge(dut.clk); await Timer(1, "ns")

    async def send(*ch):
        """offers on these channels, each until it is taken"""
        left = set(ch)
        for c in left:
            s(c + "valid").value = 1
        while left:
            await ReadOnly(); ok = {c for c in left if int(s(c + "ready").value)}
            await edge()
            for c in ok:
                s(c + "valid").value = 0
            left -= ok

    async def answer(ch):
        while True:
            await ReadOnly(); ok = int(s(ch + "valid").value)
            await edge()
            if ok:
                return

    def put(v):
        s("awaddr").value = HR.R_CTRL; s("wdata").value = v; s("araddr").value = HR.R_CTRL

    async def cross():
        """an answer to the master on its clock, and its next offer back"""
        await Timer(3 * FAST, "ns")
        await edge(); await edge()

    async def one(kind, n):
        up[0] = 0
        put(HR.CTRL_RST)
        if kind == "beside":
            await send("aw", "w", "ar")
        else:
            await send("aw", "w"); await answer("b")
        for k in range(n):
            if kind == "crossed":
                await cross()
            if k or kind != "beside":
                await send("ar")
            await answer("r")
        if kind == "crossed":
            await cross()
        put(0)
        await send("aw", "w"); await answer("b")
        for _ in range(12):
            await edge()
        assert not int(dut.rst.value)
        return up[0]

    seen = {}
    for kind in ("ordered", "beside", "crossed"):
        c = [await one(kind, n) for n in range(1, HR.RST_READS + 3)]
        seen[kind] = c
        dut._log.info(f"{kind}: {c} clocks of reset for 1, 2, .. reads; {next((i + 1 for i, x in enumerate(c) if x >= HR.RST_CLOCKS), None)} reads reach {HR.RST_CLOCKS}")
    least = min(b - a for c in seen.values() for a, b in zip(c[1:], c[2:]))
    dut._log.info(f"one more read: {least} clocks at least")
    for kind, c in seen.items():
        assert c[HR.RST_READS - 1] >= HR.RST_CLOCKS, f"{kind}: {HR.RST_READS} reads hold the reset for {c[HR.RST_READS - 1]} clocks, {HR.RST_CLOCKS} are asked for"
        assert c[0] < HR.RST_CLOCKS, f"{kind}: one read alone holds it for {c[0]} clocks?"
    assert least >= HR.RST_READ_CLOCKS, f"a read holds the reset for {least} clocks, host_regs.py says {HR.RST_READ_CLOCKS}"
    # and as the benches give it
    up[0] = 0
    n = await HR.soft_reset(ax)
    assert n == up[0], f"soft_reset counts {n} clocks, there were {up[0]}"
    dut._log.info(f"OK: {dict(reset_lengths=sum(map(len, seen.values())), least=min(c[HR.RST_READS - 1] for c in seen.values()), bench=n)}")


@cocotb.test()
async def hard(dut):
    await fresh(dut)
    every = (1 << len(dut.rst_e)) - 1; n = 0
    for asleep in (True, False, True):
        await ClockCycles(dut.clk, HOLD + 20 if asleep else 1); await Timer(1, "ns")
        assert int(dut.dec_shut.value) == asleep
        dut.aresetn.value = 0
        for u in TH.decoders(dut):
            u.u_rc.g_inter.u_rf.ast.value = A_AR
        up, edges = [], 0
        for k in range(HR.RST_CLOCKS + 4):                   # clock k: k edges since aresetn fell
            if k == HR.RST_CLOCKS:
                dut.aresetn.value = 1
            await FallingEdge(dut.clk); await ReadOnly()     # what the next edge finds
            r = int(dut.rst_e.value); assert r in (0, every), f"{r:b}"
            up.append(r != 0); edges += r != 0 and int(dut.u_gate.u_g.en.value)
            offers = [int(getattr(dut, p + "arvalid").value) for p in ("m_axi_", "m_rf_axi_", "m_rf2_axi_")]
            assert offers == [0, int(k == 0), 0], f"{k} edges after aresetn fell: offers {offers}"
            assert k != 1 or int(dut.u_dec.m_rf_axi_arvalid.value), "dec_top had its reset with the first edge: nothing shown"
            await RisingEdge(dut.clk); await Timer(1, "ns")
        assert up == [False] + [True] * HR.RST_CLOCKS + [False] * 3, up
        assert edges == HR.RST_CLOCKS, f"{edges} edges in {HR.RST_CLOCKS} clocks of reset"
        n += 1
    dut._log.info(f"OK: {dict(hard_resets=n, edges=edges)}")
