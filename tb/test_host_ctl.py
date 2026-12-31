"""host_ctl (rtl/host_ctl.sv) against a model written from its register list, every output in every clock: random causes, writes with random byte
enables, clears in the very clock of a cause (counted), a watchdog of 2^HC_UNIT clocks a unit, resets. A cause must never be lost."""
import random
import os
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

UNIT = int(os.environ.get("HC_UNIT") or 16)


@cocotb.test()
async def host_ctl_random(dut):
    rng, n = random.Random(39), dict(clear_and_set=0, fired=0, irqs=0, locked=0, masked=0, stops=0)
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    st = mask = lim = lock = irq = ok = cnt = 0
    busy = pin = 1; calm = 0
    for i in range(int(os.environ.get("HC_ITERS", "200000"))):
        rstn = int(i > 3 and rng.random() > 0.0005)
        we = int(rng.random() < 0.15); wa = rng.randrange(4); ws = rng.choice((15, 15, 15, rng.randrange(16)))
        wd = rng.getrandbits(32)
        if wa == 2: wd = rng.choice((0, 1, 2, 3, 1 << 8, 1 << 16)) if rng.random() < 0.3 else 1 | rng.getrandbits(16) << 16
        if wa == 2 and rng.random() < 0.8: we = 0            # let it run
        if wa == 3 and rng.random() < 0.95: wd &= ~1
        ev = rng.getrandbits(8) & rng.getrandbits(8) & rng.getrandbits(8) if rng.random() < 0.3 else 0
        calm = calm - 1 if calm else rng.randrange(6 << UNIT) if rng.random() < 0.02 else 0
        step = int(not calm and rng.random() < 0.1)
        if not calm and rng.random() < 0.01: busy = rng.randrange(4) > 0
        if rng.random() < 0.001: pin ^= 1
        ra = rng.randrange(4)
        for s, v in dict(aresetn=rstn, we=we, wa=wa, wd=wd, ws=ws, ev=ev, busy=busy, step=step, read_en=pin, ra=ra).items():
            getattr(dut, s).value = v
        # what the next edge makes of it
        hit = int(busy and lim and cnt == (lim << UNIT) - 1)
        came = ev & 0xBF | hit << 6
        if not rstn:
            st = mask = lim = lock = irq = ok = cnt = 0
        else:
            w = lambda a: we and wa == a
            clear = wd & 0xFF if w(0) and ws & 1 else 0
            n["clear_and_set"] += bool(clear & came & st); n["fired"] += hit
            irq_was, irq = irq, int(st & mask != 0); n["irqs"] += irq and not irq_was; n["masked"] += bool(st & ~mask) and not irq
            cnt = 0 if not busy or step or hit or not lim or w(2) else cnt + 1
            n["stops"] += bool(step and lim)
            st = st & ~clear | came
            if w(1) and ws & 1: mask = wd & 0xFF
            if w(2): lim = lim & ~(0xFF if ws & 1 else 0) & ~(0xFF00 if ws & 2 else 0) | wd & ((0xFF if ws & 1 else 0) | (0xFF00 if ws & 2 else 0))
            if w(3) and ws & 1 and wd & 1: lock = 1
            ok = int(pin and not lock); n["locked"] += lock
        await FallingEdge(dut.clk)
        got = int(dut.irq.value), int(dut.read_ok.value), int(dut.rd.value)
        want = irq, ok, (st, mask, lim, ok << 1 | lock)[ra]
        assert got == want, f"clock {i}: irq, read_ok, word {ra} are {got}, not {want}"
    dut._log.info(f"OK: {n}")
