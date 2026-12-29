"""recon_top alone on the recorded ports of a decoder run (tools/recon_replay.py, which writes the top): every output compared, clock by clock."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles


@cocotb.test()
async def replay(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    while not int(dut.fin.value):
        await ClockCycles(dut.clk, 200)
        assert not int(dut.bad.value), f"an output differs from the recording in clock {int(dut.first.value)}"
    n = int(dut.n.value); assert n > 1000, f"only {n} clocks"
    dut._log.info(f"OK: {n} clocks, every output as recorded")
