"""lr_stream from an unknown state, as a chip comes up (K60-32): every register random (TS_XINIT, one start a simulation), a reset of
one clock, then one small plane. Until the plane begins nothing may come out; its samples must be the model's; and it must take exactly the
clocks that the same plane takes when it is sent once more: a count left over from power-on shows as a delay only.
Run by tb/lr_poweron.py, which builds once and starts it for a list of seeds."""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

import lr_model as lrm
import test_lr_stream as T


@cocotb.test()
async def lr_poweron(dut):
    seed = int(os.environ["TS_XINIT"]); rng = random.Random(f"power-on {seed}")
    # half of the starts: one column of a few lines, sent at once, so that the first line is due while a leftover count still runs
    short = seed % 2 == 0
    os.environ["LS_TYPES"] = "s" if short else rng.choice(["s", "w", "sw"])
    os.environ["LS_W"] = "8" if short else str(rng.randint(8, 40)); os.environ["LS_H"] = "8" if short else str(rng.randint(8, 40))
    hdr, state, dbl, cdef, fmt = T.make_picture(random.Random(f"shape {seed}"), random.Random(f"samples {seed}"), 0)
    post = lrm.LoopRestoration(hdr, state, dbl, cdef).apply()
    p = rng.randrange(hdr.NumPlanes)
    for s in ("band_start", "in_valid", "in_line", "in_y", "row0", "pic_rows", "n_blk", "n_col", "first_band", "last_band", "en", "plane",
              "ssx", "ssy", "pl_w", "pl_h", "u_log2", "u_rows", "u_cols", "lrr_rec", "out_hold", "bl_rd"):
        getattr(dut, s).value = 0
    dut.bit_depth.value = hdr.BitDepth
    dut.rst.value = 1                                        # up before the first edge
    await Timer(5, "ns")
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start(start_high=False))
    await RisingEdge(dut.clk); await Timer(2, "ns")
    dut.rst.value = 0
    idle = 0 if short else rng.randint(0, 12)
    for k in range(idle):
        await ReadOnly()
        assert not int(dut.out_valid.value) and not int(dut.busy.value), f"start {seed}: a line or busy {k} clocks after the reset, before any plane"
        await RisingEdge(dut.clk); await Timer(2, "ns")
    took = []
    stats = dict(planes=0, planes_off=0, lines=0, changed=0, stripes=0, odd_w=0, odd_h=0, end_below_stripe=0, units_n=0, units_w=0, units_s=0, unit_reads=0,
                 store_blocks=0, nogap_clocks=0, nogap_lines=0, hold_clocks=0, hold_lines_max=0, resets=0, resets_in_sgr=0)
    for again in range(2):
        t = cocotb.utils.get_sim_time("ns")
        await T.one_plane(dut, hdr, state, dbl, cdef, post, p, 64, random.Random(f"send {seed}"), f"start {seed}{' again' if again else ''} {fmt} {hdr.UpscaledWidth}x{hdr.FrameHeight}", stats)
        took.append(int((cocotb.utils.get_sim_time("ns") - t) // 10))
    assert took[0] == took[1], f"start {seed}: the first plane took {took[0]} clocks, the same plane later {took[1]}"
    dut._log.info(f"START {seed}: plane {p} of {fmt} {hdr.UpscaledWidth}x{hdr.FrameHeight}, {idle} clocks after the reset, {took[0]} clocks, units_s {stats['units_s']}")
