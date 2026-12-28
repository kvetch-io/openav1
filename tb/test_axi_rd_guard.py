"""axi_rd_guard between a random requester and a random memory, resets at any clock (RG_N of them), some again while it drains. A
beat carries the address of the request it answers: the requester must get exactly the beats of what it asked for since its
last reset, in order; on the bus an offer stands still until taken, no new one comes while something is owed after a reset, and
one comes two clocks after nothing is. Addresses use all 40 bits, lengths all 8, and up to 120 bursts are owed at once. The requester
lets beats wait (K60-281): one it does not take stays on the bus and counts as owed; after a reset it is taken whatever the requester says."""
import os
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer


@cocotb.test()
async def resets(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    rng = random.Random(3)
    for s in ("quit", "e_araddr", "e_arlen", "e_arvalid", "m_arready", "m_rlast", "m_rvalid", "aresetn", "e_rready"):
        getattr(dut, s).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.aresetn.value = 1
    n = int(os.environ.get("RG_N", "2000"))
    req, want, bus, offer = None, [], [], None                # requester's offer; beats it is owed; the memory's bursts [addr, beats left]; untaken bus offer
    resets_ = held = late = beats = most = free = waits = 0; cap = 60
    p_ar = p_r = 0.5; p_rr = 1; r = took = False
    gone, owed_old = False, 0                                 # the requester is cleared from the clock after quit; old bursts still owed
    while resets_ < n:
        if rng.random() < (0.004 if cap == 120 else 0.02):        # (long enough for 120 bursts)
            p_ar, p_r = rng.choice([(1, 1), (0.05, 0.9), (0.9, 0.05), (0.5, 0.5), (1, 0.02)]); cap = rng.choice([4, 60, 120]); p_rr = rng.choice([1, 1, 0.5, 0.1])
        q = rng.random() < (0.004 if cap == 120 else 0.02 if resets_ % 3 else 0.2)
        if req is None and not gone and len(bus) + (offer is not None) < cap and rng.random() < 0.5:
            req = (rng.getrandbits(40), rng.choice([0, 0, 0, 1, rng.randint(0, 7), rng.randint(0, 255) if rng.random() < 0.15 else 0]))
        dut.quit.value = q
        dut.e_arvalid.value = req is not None
        dut.e_araddr.value, dut.e_arlen.value = req or (rng.getrandbits(40), rng.getrandbits(8))
        dut.m_arready.value = ar = rng.random() < p_ar
        r = bool(bus) and (rng.random() < p_r or (r and not took))   # a beat on offer stays
        dut.e_rready.value = rr = rng.random() < p_rr
        dut.m_rvalid.value = r; dut.m_rlast.value = bus[0][1] == 0 if r else rng.random() < 0.5    # without rvalid it means nothing
        await ReadOnly()
        now = (int(dut.m_araddr.value), int(dut.m_arlen.value)) if int(dut.m_arvalid.value) else None
        assert offer is None or now == offer, f"the offer {offer} became {now} before it was taken"
        if owed_old and offer is None:
            assert now is None, f"a new address {now} with {owed_old} old bursts owed"
        free = 0 if owed_old or gone or offer else free + 1       # clocks with nothing owed from before the reset
        assert free < 3 or (now is not None) == (req is not None), f"the requester offers {req}, the bus sees {now}"
        got = int(dut.e_rvalid.value); took = bool(r and int(dut.m_rready.value))
        if owed_old:
            assert int(dut.m_rready.value), "an owed beat is not taken"
        elif r and not gone:
            assert int(dut.m_rready.value) == rr, "the requester's rready does not reach the bus"
        if r and not took:
            assert got or gone; waits += 1
        elif r:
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
            bus.append([now[0], now[1]]); most = max(most, len(bus))
        if q:
            resets_ += 1; held += offer is not None
            req, want, owed_old = None, [], len(bus) + (offer is not None)
        gone = q
        await RisingEdge(dut.clk)
        await Timer(1, "ns")
    assert waits > n, waits
    assert held > n // 50 and late > n and beats > n and most > 100, (held, late, beats, most)
    dut._log.info(f"OK: {{axi_rd_guard: {n} resets, {held} with an address on offer, {late} late beats thrown away, {waits} clocks with a beat waiting for the requester, {beats} beats delivered}}")
