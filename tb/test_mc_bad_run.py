"""A scaled run that rtl/mc_filt.sv cannot hold must stop the simulation at its start (K60-300). MB_RUN=w,h,x_step,y_step: the run; tools/mc_rows_faults.sh runs this with
one value too large or too small at a time and wants mc_filt's own message. A run at the limits must pass."""
import os
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
import test_mc_filt as MF


@cocotb.test()
async def mc_bad_run(dut):
    w, h, xs, ys = (int(v) for v in os.environ["MB_RUN"].split(","))
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.rst.value = 1
    for s in ("v_hold", "out_wait", "chase", "patch_we", "patch_n", "start", "direct", "wide", "patch_buf", "rbuf", "run_tag"):
        getattr(dut, s).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await RisingEdge(dut.clk)
    await Timer(1, "ns")
    await MF.start_when_ready(dut, 0, w, h, 0, 0, 0, 0, 8, 0, 0, 0, xs, ys, None, 0, 0)
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut._log.info(f"OK: a run of {w} x {h}, steps {xs}, {ys} was started")
