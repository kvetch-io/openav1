"""axi_rd_guard between a random requester and a random memory, resets at any clock (RG_N of them), some again while it drains. A
beat carries the number of the request it answers: the requester must get exactly the beats of what it asked for since its
last reset, in order; on the bus an offer stands still until taken, and no new one comes while something is owed after a reset."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer


@cocotb.test()
async def resets(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng = random.Random(3)
    for s in ("quit", "e_araddr", "e_arlen", "e_arvalid", "m_arready", "m_rlast", "m_rvalid", "aresetn"):
        getattr(dut, s).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.aresetn.value = 1
    n = int(os.environ.get("RG_N", "4000"))
    req, want, bus, offer = None, [], [], None                # requester's offer; beats it is owed; the memory's bursts [addr, beats left]; untaken bus offer
    serial = resets_ = held = late = beats = 0
    p_ar = p_r = 0.5
    gone, owed_old = False, 0                                 # the requester is cleared from the clock after quit; old bursts still owed
    while resets_ < n:
        if rng.random() < 0.02:
            p_ar, p_r = rng.choice([(1, 1), (0.05, 0.9), (0.9, 0.05), (0.5, 0.5), (1, 0.02)])
        q = rng.random() < (0.02 if resets_ % 3 else 0.2)
        if req is None and not gone and len(want) < 60 and rng.random() < 0.5:
            serial += 1; req = (serial, rng.randint(0, 7))
        dut.quit.value = q
        dut.e_arvalid.value = req is not None
        if req:
            dut.e_araddr.value, dut.e_arlen.value = req
        dut.m_arready.value = ar = rng.random() < p_ar
        r = bool(bus) and rng.random() < p_r
        dut.m_rvalid.value = r; dut.m_rlast.value = r and bus[0][1] == 0
        await ReadOnly()
        now = (int(dut.m_araddr.value), int(dut.m_arlen.value)) if int(dut.m_arvalid.value) else None
        assert offer is None or now == offer, f"the offer {offer} became {now} before it was taken"
        if owed_old and offer is None:
            assert now is None, f"a new address {now} with {owed_old} old bursts owed"
        got = int(dut.e_rvalid.value)
        if r:
            a, left = bus[0]
            if got and not gone:
                assert want and want[0] == a, f"a beat of request {a}, wanted {want[:3]}"
                want.pop(0); beats += 1
            else:
                assert a not in want, f"a beat of request {a} kept from the requester"
                late += 1
            bus[0][1] -= 1
            if left == 0:
                bus.pop(0); owed_old = max(0, owed_old - 1)
        else:
            assert not got
        if int(dut.e_arready.value) and req and not gone:
            assert ar and now == req
            want += [req[0]] * (req[1] + 1); req = None
        offer = now if now and not ar else None
        if now and ar:
            bus.append([now[0], now[1]])
        if q:
            resets_ += 1; held += offer is not None
            req, want, owed_old = None, [], len(bus) + (offer is not None)
        gone = q
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
    assert held > n // 50 and late > n and beats > n, (held, late, beats)
    dut._log.info(f"OK: {{axi_rd_guard: {n} resets, {held} with an address on offer, {late} late beats thrown away, {beats} beats delivered}}")
